-- Tasks of the tracker `tm` beside the panes: what waits for you, who is at
-- work on what and in which pane, and agents started on what is ready. A
-- verdict on a review and the answer to a question are yours: termi lets only
-- the person press them, and tm has the last word on who may.
--
-- A reading of tm is a program started, about 0.3 s of a core, so there is one
-- when the panel is shown, when an agent begins or ends its work, and once a
-- minute while one works. With nobody at work nothing of this runs.
local view = require("view")

local store, ui, json = host.storage, host.ui, host.json

local SHOWN = 12 -- seconds between readings of the first project in the panel
local LONG = 60 -- of the others, and with no panel
local LEAST = 15 -- between two readings that nobody waits for
local FOLDERS = 4 -- the new folders looked at in one reading
local AGAIN = 600 -- after that a folder with no project is looked at anew
local ALIASES = 500
local HANDED = 64 -- reviews whose words are kept
local WORDS_OF = 4000 -- characters of what was handed over
local CHOICES = 100 -- of one pick, so that it is never too large to show
local REPOSITORIES = 32 -- where the commits of a review are looked for

-- by its id: {id, name, dir, status, resources, claims, at}
local projects = {}
local panes = {} -- by its id: {id, folder, session, state}
local where = {} -- by the session of its agent: {pane, state}
local badged -- what stands on the panes; nil until this copy has said it
local shown, first -- the panel, and the project it was opened in
local stood -- the row of it the person stands on
local to -- the row they are led to, until the list is there
local noticed -- the row the last notice was of
-- by the task of a review, what is not in `tm status`: {of, project, text,
-- why, may, asked, doing}
local handed = {}
local drafts = {} -- an answer that tm did not take, by its question
local act = {} -- what a press in the panel does
local had -- whether tm was read once
local busy, again, later, timer
local broken -- why tm cannot be run at all, while it cannot
local printed -- the last reason said to the log

-- what tm answered; else nil, why in words for the person, and what tm wrote
local function tm(folder, ...)
  local ran, got = pcall(host.run,
    {argv = {"tm", "--json", ...}, cwd = folder, timeout = 30})
  if not ran then
    local why = tostring(got)
    if why:find("not on your PATH", 1, true) then
      broken = "tm is not installed, or not on the PATH of your shell"
      return nil, broken
    elseif why:find("cannot be started there", 1, true) then
      return nil, "the folder " .. folder .. " is not there any more"
    elseif why:find("took longer", 1, true) then
      return nil, "tm did not answer within 30 s"
    end
    return nil, "tm could not be run: " .. view.cut(why, 200)
  end
  broken = nil
  local ok = got.code == 0 and not got.cut
  local said = ok and got.out or got.err ~= "" and got.err or got.out
  local read, value = pcall(json.decode, said)
  value = read and type(value) == "table" and value or nil
  if ok then
    if value then return value end
    return nil, "tm gave an answer that cannot be read: is it up to date?"
  end
  local err = value and type(value.error) == "table" and value.error
  local words = err and (err.message or err.code) or said
  return nil, "tm failed: " .. view.cut(words, 200), said
end

-- ------------------------------------------------------------ the panes --

local RANK = {idle = 1, done = 2, working = 3, error = 4, blocked = 5}

local function look()
  panes, where = {}, {}
  for _, p in ipairs(host.call("pane.list").panes) do
    if p.state ~= "exited" then
      panes[p.id] = {id = p.id, folder = p.cwd, session = p.session}
    end
  end
  for _, a in ipairs(host.call("agents.list").panes) do
    local pane = panes[a.pane]
    if pane then
      for _, s in ipairs(a.status or {}) do
        if (RANK[s.state] or 0) > (RANK[pane.state] or 0) then
          pane.state = s.state
        end
      end
      -- the agent's own word, never a guess by the folder
      if a.agent_session then
        where[a.agent_session] = {pane = pane.id, state = pane.state}
      end
    end
  end
end

-- the project of a folder; what was found is kept, and `left` is how many
-- more may be asked for. With nil, why where tm could not say.
local function project_of(folder, left)
  if not folder or folder == "" then return nil end
  local known = store.get("folders") or {}
  local found = known[folder]
  if found and (found.id or host.time() - found.at < AGAIN) then
    return found.id and found or nil
  end
  if left and left.n <= 0 then return nil end
  if left then left.n = left.n - 1 end
  local got, why, said = tm(folder, "project", "get")
  -- INVALID_FIELD is tm's word for a folder of no project
  if not got and not (said and said:find("INVALID_FIELD", 1, true)) then
    if why ~= printed then print("tm project get: " .. why) end
    printed = why
    return nil, why
  end
  found = {at = host.time(), id = got and got.id, name = got and got.name,
    dir = got and (got.checkout or folder)}
  -- others may have been found while tm ran
  known = store.get("folders") or {}
  known[folder] = found
  for f, k in pairs(known) do
    if not k.id and host.time() - k.at > AGAIN then known[f] = nil end
  end
  store.set("folders", known)
  return found.id and found or nil
end

-- a project by its id: the one of the panes, else as a folder once told of it
local function known(id)
  local p = projects[id]
  if p then return p end
  for _, found in pairs(store.get("folders") or {}) do
    if found.id == id then
      return {id = id, name = found.name, dir = found.dir}
    end
  end
end

-- ---------------------------------------------------------- the readings --

-- tm says a claim and a review by their ids: the names are asked for once
local function learn(p)
  local names = store.get("names") or {}
  local function lacks(list, key)
    for _, t in ipairs(list or {}) do
      if not names[t[key]] then return true end
    end
    return false
  end
  local changed = false
  local function put(task, alias)
    if task and names[task] ~= (alias or "") then
      names[task], changed = alias or "", true
    end
  end
  for _, t in ipairs(p.status.front or {}) do put(t.id, t.alias) end
  for _, q in ipairs(p.status.waiting and p.status.waiting.questions or {}) do
    put(q.task, q.alias)
  end
  if lacks(p.status.claims, "task") then
    local got = tm(p.dir, "sessions") or {}
    for _, role in ipairs(got.roles or {}) do
      for _, s in ipairs(role.sessions or {}) do
        for _, c in ipairs(s.claims or {}) do put(c.task, c.alias) end
      end
    end
  end
  if lacks(p.status.reviews, "id") then
    local got = tm(p.dir, "list", "--status", "inReview") or {}
    for _, t in ipairs(got.tasks or {}) do put(t.id, t.alias) end
  end
  -- one that has none is not asked for again
  for _, c in ipairs(p.status.claims or {}) do
    if not names[c.task] then put(c.task, nil) end
  end
  for _, r in ipairs(p.status.reviews or {}) do
    if not names[r.id] then put(r.id, nil) end
  end
  if changed then
    local n = 0
    for _ in pairs(names) do n = n + 1 end
    store.set("names", n <= ALIASES and names or {})
  end
end

-- what is new since the last reading, also since one before this copy ran
local function tell(p)
  local seen = store.get("seen") or {}
  local before, now, new = seen[p.id], {}, {}
  local names = store.get("names") or {}
  for _, w in ipairs(view.waiting{p}) do
    local key = w.kind .. " " .. (w.question or w.task)
    now[key] = true
    if w.kind ~= "lapsed" and before and not before[key] then
      new[#new + 1] = w
    end
  end
  seen[p.id] = now
  store.set("seen", seen)
  if #new > 0 then noticed = view.row(new[1]) end
  if #new == 1 then
    local w = new[1]
    ui.notice{
      -- cut here, that what is said of it is not
      title = view.cut(view.name(names, w.task, w.title), 50)
        .. (w.kind == "review" and " is to be looked at" or " asks"),
      body = w.text or w.title,
      tone = "waits",
      action = "look",
    }
  elseif #new > 1 then
    ui.notice{title = #new .. " more wait for you", body = p.name,
      tone = "waits", action = "look"}
  end
end

local function claims_of(status)
  local all = {}
  for i, c in ipairs(status.claims or {}) do
    all[i] = c.task .. (c.session or "") .. (c.subagent or "")
  end
  table.sort(all)
  return table.concat(all, " ")
end

-- false and why where tm did not say
local function read(p)
  p.at = host.time()
  local status, why = tm(p.dir, "status")
  if not status then
    p.problem = why
    print("tm status in " .. p.name .. ": " .. why)
    return false, why
  end
  p.status, p.problem = status, nil
  -- whether one may be accepted hangs on the others
  local waits = {}
  for i, r in ipairs(status.reviews or {}) do
    waits[i] = r.id .. (r.enteredReviewAt or "")
  end
  waits = table.concat(waits, " ")
  if waits ~= p.waits then
    p.waits = waits
    for _, got in pairs(handed) do
      if got.project == p.id then got.asked = nil end
    end
  end
  local claims = claims_of(status)
  -- a resource is taken and given back with a claim
  if claims ~= p.claims then
    local got = tm(p.dir, "resources")
    if got then p.resources, p.claims = got.resources, claims end
  end
  learn(p)
  tell(p)
  return true
end

-- the first one is the one the panel was opened in, the rest by their names
local function listed()
  local all = {}
  for _, p in pairs(projects) do
    if p.status then all[#all + 1] = p end
  end
  table.sort(all, function(a, b)
    if (a.id == first) ~= (b.id == first) then return a.id == first end
    if a.name ~= b.name then return a.name < b.name end
    return a.id < b.id
  end)
  return all
end

-- what a review was handed over with is asked for when the person stands on
-- it, once for each time it was handed over, and whether it may be accepted
-- once for each change of what waits
local function review_of(row)
  local kind, id, task = view.of(row)
  local p = kind == "review" and projects[id]
  for _, r in ipairs(p and p.status and p.status.reviews or {}) do
    if r.id == task then return p, r end
  end
end

local function words_of(p, r, got)
  local said, why = tm(p.dir, "deliverables", r.id)
  if not said then
    -- asked again the next time the person comes to it
    got.why, got.of = why, false
    return
  end
  local words = {}
  for _, d in ipairs(said.deliverables or {}) do
    if type(d.content) == "string" and d.content ~= "" then
      words[#words + 1] = d.content
    end
  end
  got.text = view.cut(table.concat(words, "\n\n"), WORDS_OF)
end

local function hand(row)
  local p, r = review_of(row)
  if not p then return end
  local got = handed[r.id]
  if not got or got.of ~= r.enteredReviewAt then
    got = {of = r.enteredReviewAt, at = host.time(), project = p.id}
    handed[r.id] = got
    words_of(p, r, got)
    if stood == row then ui.redraw() end
  end
  if not got.asked then
    got.asked = true
    -- nil from a tm that has no word for it: then the press says it
    local may = tm(p.dir, "task", "admission", r.id)
    if may or got.may then
      got.may = may
      if stood == row then ui.redraw() end
    end
  end
  local n, oldest = 0, nil
  for task, h in pairs(handed) do
    n = n + 1
    if task ~= r.id and (not oldest or h.at < handed[oldest].at) then
      oldest = task
    end
  end
  if n > HANDED then handed[oldest] = nil end
end

-- where a commit of `p` may be: its own repository, then the others that the
-- panes have been in
local function folders_of(p)
  local all = {}
  local known_dirs = store.get("folders") or {}
  for folder, k in pairs(known_dirs) do all[k.dir or folder] = 2 end
  -- those that are open now before those that were
  for _, pane in pairs(panes) do
    local folder = pane.folder or ""
    all[(known_dirs[folder] or {}).dir or folder] = 1
  end
  all[p.dir] = nil
  local found = {}
  for dir in pairs(all) do
    if dir:find("^/") or dir:find("^%a:[/\\]") then found[#found + 1] = dir end
  end
  table.sort(found, function(a, b)
    if all[a] ~= all[b] then return all[a] < all[b] end
    return a < b
  end)
  table.insert(found, 1, p.dir)
  return {table.unpack(found, 1, REPOSITORIES)}
end

function act.chosen(row)
  stood, to = row, nil
  ui.redraw()
  hand(row)
end

-- has the person stand on a row: the list says so with `chosen`
local function lead(row)
  stood, to = row, row
  ui.redraw()
end

ui.panel(function()
  local failed = {}
  for _, p in pairs(projects) do
    if p.problem then failed[#failed + 1] = p end
  end
  table.sort(failed, function(a, b) return a.name < b.name end)
  return view.panel{projects = listed(), names = store.get("names") or {},
    where = where, failed = failed, broken = broken, at = stood, to = to,
    about = handed, looked = store.get("looked") or {}, drafts = drafts, folders = folders_of, read = had,
    act = act}
end)

local function publish()
  local all, names = listed(), store.get("names") or {}
  had = true
  ui.redraw()
  -- one handed over again meanwhile has other words
  if shown and stood then hand(stood) end
  ui.status(view.status(all))
  local want, owners = view.badges(all, names, where)
  store.set("owners", owners)
  local said = {}
  for pane, badge in pairs(want) do
    said[pane] = badge.tone .. badge.text
    if not badged or badged[pane] ~= said[pane] then
      -- the pane may have closed by now, or be one too many
      if not pcall(ui.badge, pane, badge) then said[pane] = nil end
    end
  end
  for pane in pairs(badged or store.get("badged") or {}) do
    if not want[pane] and panes[pane] then pcall(ui.badge, pane) end
  end
  badged = said
  store.set("badged", said)
end

-- reads what is due, `least` seconds after it was last read; with the panel
-- shown the projects but the first one wait longer, unless `all` are wanted
local function refresh(least, all)
  if busy then
    again = true
    return
  end
  busy = true
  local ok, why = pcall(function()
    repeat
      again = false
      look()
      local left, here = {n = FOLDERS}, {}
      for _, pane in pairs(panes) do
        local found = project_of(pane.folder, left)
        if found then
          local p = projects[found.id] or {id = found.id}
          p.name, p.dir = found.name, found.dir
          p.works = p.works or pane.state == "working"
          here[found.id] = p
        end
      end
      projects = here
      for id, p in pairs(here) do
        local wait = shown and not all and id ~= first and LONG or least
        if not p.at or host.time() - p.at >= wait then read(p) end
      end
      first = first and here[first] and first or (listed()[1] or {}).id
      publish()
    until not again
  end)
  busy = false
  if not ok then print(why) end
  if timer then host.cancel(timer) end
  timer = nil
  local works = false
  for _, p in pairs(projects) do
    works, p.works = works or p.works, nil
  end
  if shown or works then
    timer = host.after(shown and SHOWN or LONG, function()
      timer = nil
      refresh(0)
    end)
  end
end

-- soon, once for all that happens until then
local function soon(seconds, least)
  if not later then
    later = host.after(seconds, function()
      later = nil
      refresh(least)
    end)
  end
end

host.on("pane.program_status_changed", function() soon(2, LEAST) end)

host.on("panel.shown", function(at)
  shown = true
  local found = at and project_of(at.cwd)
  first = found and found.id
  refresh(0, true)
end)

host.on("panel.hidden", function() shown, first = false, nil end)

-- ----------------------------------------------------------- the actions --

local function fail(why) error(why, 0) end

-- why nothing could be listed, where tm is the reason
local function trouble()
  if broken then return broken end
  for _, p in pairs(projects) do
    if p.problem then return p.name .. ": " .. p.problem end
  end
end

-- the projects of the panes, read now where none was yet
local function all_listed()
  if #listed() == 0 then
    if busy then fail("tm is still being read: press again in a moment") end
    refresh(0)
  end
  return listed()
end

-- the project of the pane it was asked for in
local function here(at)
  local found, why = project_of(at.cwd)
  if not found then return nil, why end
  return projects[found.id]
    or {id = found.id, name = found.name, dir = found.dir}
end

-- the project of the pane, else the one the person names; nil where they
-- name none
local function choose(at)
  local p, why = here(at)
  if p then return p end
  if broken then fail(broken) end
  local all = all_listed()
  if #all == 0 then
    fail(why or trouble() or "this pane is in no project of tm, and no other "
      .. "is: go to a folder of one, or run `tm setup` here")
  end
  local rows = {}
  for i, q in ipairs(all) do
    rows[i] = {id = q.id, title = q.name, detail = q.dir}
  end
  local id = ui.pick{title = "This pane is in no project: which one?",
    rows = rows}
  return id and known(id)
end

-- what a press is of is read anew: it may have changed since the last reading
local function read_now(p)
  local ok, why = read(p)
  if not ok then fail(p.name .. ": " .. why) end
  return p.status
end

local function name_of(task, title)
  return view.name(store.get("names") or {}, task, title)
end

-- a pane of tm itself, one for each project
local function open(p, at)
  look()
  local open_in = store.get("open") or {}
  local pane = open_in[p.id]
  if not (pane and panes[pane]) then
    if not at.pane then fail("go to a pane first: tm opens beside it") end
    local ran, made = pcall(host.call, "pane.split", {pane = at.pane,
      dir = "row", cwd = p.dir, command = {"tm", "tui"}, label = "tm"})
    if not ran then
      fail("tm could not be opened beside this pane: "
        .. view.cut(tostring(made), 200) .. ". Run `tm tui` in " .. p.dir)
    end
    pane = made.pane
    open_in[p.id] = pane
    store.set("open", open_in)
  end
  ui.show{pane = pane}
end

-- of the pane's badge, else of its folder
host.on("action.open", function(at)
  local owner = at.pane and (store.get("owners") or {})[at.pane]
  local p = owner and known(owner) or choose(at)
  if p then open(p, at) end
end)

-- the panel over the panes, at what the last notice was of, else at what waits
-- longest
host.on("action.look", function()
  local waits = view.waiting(all_listed())
  if #waits == 0 then fail(trouble() or "nothing waits for you") end
  local row = view.row(waits[1])
  for _, w in ipairs(waits) do
    if view.row(w) == noticed then row = noticed end
  end
  noticed = nil
  lead(row)
  ui.show{panel = "spread"}
end)

-- every agent that is in a pane, those of the pane's project first
host.on("action.go", function(at)
  local among = {}
  local mine = here(at)
  if broken then fail(broken) end
  for _, p in ipairs(all_listed()) do
    if mine and p.id == mine.id then
      table.insert(among, 1, p)
    else
      among[#among + 1] = p
    end
  end
  if #among == 0 then fail(trouble() or "no pane is in a project of tm") end
  look()
  local rows, found = {}, {}
  for _, p in ipairs(among) do
    for _, c in ipairs(p.status.claims or {}) do
      local pane = where[c.session]
      if pane and not found[c.task] and #rows < CHOICES then
        found[c.task] = pane.pane
        rows[#rows + 1] = {id = c.task, title = name_of(c.task, c.title),
          detail = view.cut(
            #among > 1 and p.name .. ": " .. c.title or c.title, 100)}
      end
    end
  end
  if #rows == 0 then fail("no agent in a pane here holds a task") end
  local id = rows[1].id
  if #rows > 1 then
    local title = #among > 1 and "Agents at work"
      or "At work in " .. among[1].name
    id = ui.pick{title = title, rows = rows}
  end
  if id then ui.show{pane = found[id]} end
end)

-- how each agent takes its first words and goes on asking; after a `--` a word
-- that begins with a dash is no flag
local WORDS = {agy = {"-i"}, opencode = {"--prompt"}}

local function form(p, name, title)
  local agent = host.settings.get("agent")
  local words = {table.unpack(WORDS[agent] or {"--"})}
  words[#words + 1] = {field = "words"}
  -- a function, as a `%` in the name would mean something in a text
  local take = host.settings.get("words"):gsub("{task}", function()
    return name
  end)
  return {
    title = "Start " .. agent .. " on " .. title,
    submit = "Start",
    fields = {
      {key = "words", type = "text", title = "First words", value = take},
      {key = "model", type = "text", title = "Model",
        value = (store.get("models") or {})[agent] or ""},
      {key = "dir", type = "text", title = "Folder", value = p.dir},
    },
    run = {
      argv = {agent, {when = "model", args = {"--model", {field = "model"}}},
        {when = "words", args = words}},
      cwd = {field = "dir"},
      where = host.settings.get("where"),
    },
  }, agent
end

local function create(at, answer, label)
  local new = {cwd = answer.cwd, command = answer.argv, label = label}
  if answer.where == "background" then
    host.call("session.create", new)
    return
  end
  if answer.where == "tab" then
    new.session = at.session
    return host.call("window.create", new)
  end
  new.pane = at.pane
  new.dir = answer.where == "below" and "column" or "row"
  return host.call("pane.split", new)
end

local function start(p, task, at)
  local front, why = tm(p.dir, "front")
  if not front then fail(p.name .. ": " .. why) end
  -- a task with no alias is named to the agent by its id, to the person by
  -- its title
  local rows, titles, name = {}, {}, nil
  for i, t in ipairs(front.front or {}) do
    local id = t.alias or t.id
    titles[id] = t.alias or view.cut(t.title, 60)
    if t.id == task then name = id end
    if i <= CHOICES then
      rows[i] = {id = id, title = t.alias or t.title,
        detail = view.cut(t.title, 100)}
    end
  end
  if task and not name then
    soon(1, 0)
    fail(view.cut(name_of(task, "this task"), 80)
      .. " is ready no more: somebody took it, or it was closed")
  end
  if #rows == 0 then
    fail("nothing is ready in " .. p.name .. ": open tm to see why")
  end
  name = name or ui.pick{title = "Start an agent on", rows = rows}
  if not name then return end

  local ask, agent = form(p, name, titles[name])
  local answer = ui.form(ask)
  if not answer then return end
  local models = store.get("models") or {}
  models[agent] = answer.values.model
  store.set("models", models)

  local ran, made = pcall(create, at, answer, titles[name])
  if not ran then
    fail(agent .. " could not be started in " .. tostring(answer.cwd) .. ": "
      .. view.cut(tostring(made), 200))
  end
  if made then ui.show{pane = made.pane} end
  soon(5, 0)
end

host.on("action.start", function(at)
  local p = choose(at)
  if p then start(p, nil, at) end
end)

-- ------------------------------------------------- the presses beside it --

function act.open(p) return function(_, who) open(p, who) end end
function act.pane(pane) return function() ui.show{pane = pane} end end
function act.start(p, task)
  return function(_, who) start(p, task, who) end
end
function act.lead(row) return function() lead(row) end end

-- kept in the store: the app tells it once, and a plugin started anew would
-- not know what the person had read
function act.seen(p, r)
  return function(seen, files, missing)
    local looked, waits = store.get("looked") or {}, {}
    for _, x in ipairs(p.status and p.status.reviews or {}) do
      waits[x.id] = true
    end
    for task, x in pairs(looked) do
      if p.status and x.project == p.id and not waits[task] then
        looked[task] = nil
      end
    end
    looked[r.id] = {project = p.id, of = view.key(r), seen = seen, files = files,
      missing = missing}
    store.set("looked", looked)
    ui.redraw()
  end
end

-- what tm did not take is said in its words, with tm itself for the rest
local function refused(p, why, at)
  if ui.confirm{title = "tm did not take it", body = why, yes = "Open tm",
      no = "Close"} then
    open(p, at)
  end
end

local function drop(list, key, id)
  for i, x in ipairs(list or {}) do
    if x[key] == id then return table.remove(list, i) end
  end
end

-- gives `r` a verdict, if it still is what the person looked at
local function judge(p, r, words, at, ...)
  local got = handed[r.id] or {}
  got.doing = words
  ui.redraw()
  local ok, why = pcall(function(...)
    local now
    for _, x in ipairs(read_now(p).reviews or {}) do
      if x.id == r.id then now = x end
    end
    local name = view.cut(name_of(r.id, r.title), 80)
    if not now then
      fail(name .. " waits for you no more: it was accepted or sent back "
        .. "meanwhile")
    elseif now.enteredReviewAt ~= r.enteredReviewAt then
      fail(name .. " was handed over again meanwhile: look at it anew")
    end
    local took, no = tm(p.dir, "task", "verify", r.id, ...)
    if took then
      drop(p.status.reviews, "id", r.id)
      handed[r.id] = nil
    end
    return no
  end, ...)
  got.doing, got.asked = nil, nil
  ui.redraw()
  -- what waited for it may be accepted now
  soon(1, 0)
  if not ok then fail(why) end
  if why then refused(p, why, at) end
end

function act.accept(p, r)
  return function(_, who)
    local commits = #view.commits(r) > 0
    local got = view.looked(store.get("looked") or {}, r)
    local left = got and got.files - got.seen
    local title
    if not got then
      title = "Accept with no file listed?"
    elseif left > 0 then
      title = "Accept with " .. left .. " of " .. got.files
        .. " files not looked at?"
    elseif got.hidden > 0 then
      title = "Accept with " .. got.hidden .. " of " .. #view.commits(r)
        .. " commits not listed?"
    end
    if commits and title and not ui.confirm{title = title, body = r.title,
        yes = "Accept", no = "Not yet"} then
      return
    end
    -- with a commit that is not listed nobody knows how many files are left
    local whole = commits and got and got.hidden == 0
    judge(p, r, "Accepting…", who, "--unrev=" .. (whole and left or -1))
  end
end

local function trimmed(text)
  return type(text) == "string" and text:match("^%s*(.-)%s*$") or ""
end

function act.back(p, r)
  return function(_, who)
    local answer = ui.form{title = view.cut("Send back: " .. r.title, 100),
      submit = "Send back", fields = {
        {key = "reason", type = "text", title = "What is to be done",
          label = "The agent that takes it again reads this", lines = 5}}}
    if not answer then return end
    local reason = trimmed(answer.values.reason)
    if reason == "" then
      fail("say what is to be done: the agent has nothing else to go by")
    end
    judge(p, r, "Sending it back…", who, "--reject", "--reason=" .. reason)
  end
end

function act.answer(p, task, question)
  return function(text, who)
    text = trimmed(text)
    if text == "" then return end
    local took, why = tm(p.dir, "task", "answer", task, question,
      "--text=" .. text)
    drafts[question] = not took and text or nil
    if took and p.status and p.status.waiting then
      drop(p.status.waiting.questions, "question", question)
    end
    ui.redraw()
    soon(1, 0)
    if not took then refused(p, why, who) end
  end
end
