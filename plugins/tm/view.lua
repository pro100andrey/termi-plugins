-- What the readings of tm come to, as the places of termi have it. Nothing is
-- asked or run here: what a press does is given.
--
-- A project is {id, name, status, resources}, `status` as `tm --json status`
-- has it. `names` gives the alias of a task by its id, `where` the pane of an
-- agent by the id of its session.
local ui = host.ui
local view = {}

-- the ready tasks of one project that are listed
local READY = 8

local MARKS = {blocked = "waits", error = "bad", working = "busy"}

local function cut(text, most)
  local ends = utf8.offset(text, most + 1)
  return ends and text:sub(1, utf8.offset(text, most) - 1) .. "…" or text
end

view.cut = cut

-- what is listed: a view is 256 KiB at most, and what is said beside the list
-- has its share; the rest is said by number
local ROWS, BYTES = 1500, 160 * 1024
local TEXT, TITLE = 100, 160
-- the commits of one review that are read together
local COMMITS = 50

function view.age(seconds)
  if not seconds or seconds < 60 then return "now" end
  seconds = math.floor(seconds)
  if seconds < 3600 then return seconds // 60 .. " min" end
  if seconds < 48 * 3600 then return seconds // 3600 .. " h" end
  return seconds // 86400 .. " d"
end

local function many(n, one, more)
  return n .. " " .. (n == 1 and one or more)
end

-- the id of a row says what it is of: view.of reads it
local function id(kind, project, ...)
  return table.concat({kind, project.id, ...}, " ")
end

function view.of(row)
  local kind, project, task = row:match("^(%S+) (%S+) (%S+)")
  return kind, project, task
end

function view.name(names, task, title)
  local alias = names[task]
  return alias and alias ~= "" and alias or title
end

-- the commits that a review was handed over with
function view.commits(review)
  local found, named = {}, {}
  for _, d in ipairs(review.deliverables or {}) do
    if d.kind == "git_commit" or d.kind == "commit" then
      local hash = (d.reference or ""):match("^%x+")
      hash = hash and hash:lower()
      if hash and #hash >= 7 and #hash <= 64 and not named[hash] then
        named[hash] = true
        found[#found + 1] = hash
      end
    end
  end
  return found
end

-- which commits a review has, in short: with others it is to be read anew
function view.key(review)
  local key = {}
  for i, hash in ipairs(view.commits(review)) do key[i] = hash:sub(1, 12) end
  return table.concat(key, " ")
end

-- what the person had open of the files of a review, by what is kept in
-- `looked`: {seen, files, hidden}, `hidden` its commits whose files are not
-- listed. Nil where nothing is known of these commits
function view.looked(looked, review)
  local got = looked[review.id]
  if not got or got.of ~= view.key(review) then return nil end
  return {seen = got.seen, files = got.files, hidden = (got.missing or 0)
    + math.max(0, #view.commits(review) - COMMITS)}
end

-- what waits for the person, with what waits longest first
function view.waiting(projects)
  local found = {}
  for _, p in ipairs(projects) do
    for _, r in ipairs(p.status.reviews or {}) do
      found[#found + 1] = {kind = "review", project = p, task = r.id,
        title = r.title, age = r.waitingSeconds or 0, review = r}
    end
    for _, q in ipairs((p.status.waiting or {}).questions or {}) do
      found[#found + 1] = {kind = "question", project = p, task = q.task,
        title = q.title, age = q.ageSeconds or 0, question = q.question,
        text = q.text}
    end
    for _, c in ipairs(p.status.claims or {}) do
      if c.lapsed then
        found[#found + 1] = {kind = "lapsed", project = p, task = c.task,
          title = c.title, age = c.silentSeconds or 0}
      end
    end
  end
  table.sort(found, function(a, b)
    if a.age ~= b.age then return a.age > b.age end
    return a.task < b.task
  end)
  return found
end

-- about how much of a view a row is
local function size(row)
  local n = 160
  for _, v in pairs(row) do
    n = n + (type(v) == "string" and #v or 60)
  end
  return n
end

-- the groups, those of `order` first served, each as far as there is room
local function fit(groups, order)
  local rows, bytes = 0, 0
  for _, key in ipairs(order) do
    for _, g in ipairs(groups) do
      if g.id:match("^%S+") == key then
        local kept = {}
        for _, row in ipairs(g.rows) do
          rows, bytes = rows + 1, bytes + size(row)
          if rows > ROWS or bytes > BYTES then break end
          kept[#kept + 1] = row
        end
        if #kept < #g.rows then
          g.count = g.count or #g.rows
          kept[#kept + 1] = {id = "more " .. g.id, mark = "quiet",
            title = #g.rows - #kept .. " more are not listed",
            detail = "see them in tm"}
        end
        g.rows = kept
      end
    end
  end
end

-- the words that are there, with commas
local function said(...)
  local words = {}
  for i = 1, select("#", ...) do
    local w = select(i, ...)
    if w and w ~= "" then words[#words + 1] = w end
  end
  return table.concat(words, ", ")
end

-- as Markdown has it: a title may have what Markdown reads as its own
local function plain(text)
  return (text:gsub("[%c]+", " "):gsub("[\\`*_%[%]<>#|~]", "\\%0"))
end

local function ago(seconds)
  local age = view.age(seconds)
  return age == "now" and "just now" or age .. " ago"
end

-- What the panel is made of: `projects`, `names` and `where` as above,
-- `failed` the projects tm did not answer for, `broken` why tm cannot be run
-- at all, `at` the row the person stands on and `to` the one they are led to,
-- `about` what is known of a review beside what `tm status` says, by its task:
-- {text, why, may, doing}, `looked` what they had open of its files, as
-- view.looked reads it, `drafts` an answer tm did not take, by
-- its question, `folders` where the commits of a project may be, `read`
-- whether tm was read at all yet, and `act` what a press does.

-- the row of what waits
function view.row(w)
  return id(w.kind, w.project, w.task, w.question)
end

-- the groups of rows, and by the id of a row what is said beside it
local function listed(s)
  local several = #s.projects > 1
  local groups, about = {}, {}
  local function group(key, title, rows, more)
    if #rows > 0 then
      local g = {id = key, title = title, rows = rows}
      for k, x in pairs(more or {}) do g[k] = x end
      groups[#groups + 1] = g
    end
  end
  local function alias(task)
    local name = s.names[task]
    return name ~= "" and name or nil
  end
  local function project(p) return several and p.name or nil end

  local rows = {}
  for i, p in ipairs(s.failed) do
    local row = {id = id("problem", p, "-"), mark = "bad",
      title = p.name .. ": not read", detail = cut(p.problem, TEXT)}
    rows[i] = row
    about[row.id] = {title = row.title, of = p, text = p.problem}
  end
  group("problems", "Not read", rows)

  local asks, reviews, order = {}, {}, {}
  for _, w in ipairs(view.waiting(s.projects)) do
    local p = w.project
    local row = {id = view.row(w), value = view.age(w.age),
      title = cut(w.title, TITLE)}
    local of = {title = w.title, of = p, task = w.task}
    about[row.id] = of
    if w.kind == "review" then
      local r = w.review
      of.review, of.commits = r, view.commits(r)
      local n = #of.commits
      row.detail = cut(said(r.submittedBy,
        n == 0 and "no commit" or many(n, "commit", "commits"),
        alias(w.task)), TEXT)
      -- what waits longest is first, and its project with it
      if not reviews[p.id] then
        reviews[p.id] = {}
        order[#order + 1] = p
      end
      table.insert(reviews[p.id], row)
      of.said = said(p.name, alias(w.task), "handed over "
        .. (r.submittedBy and "by " .. r.submittedBy .. " " or "")
        .. ago(w.age), (r.priorComments or 0) > 0 and "sent back before")
    else
      local asked = w.kind == "question"
      row.mark = "waits"
      if asked then row.title = cut(w.text or w.title, TITLE) end
      row.detail = cut(said(asked and "asks" or "its claim ran out",
        project(p), alias(w.task)), TEXT)
      asks[#asks + 1] = row
      of.said = said(p.name, alias(w.task), asked and "asked " .. ago(w.age)
        or "silent for " .. view.age(w.age))
      of.text = asked and w.text
        or "Its claim ran out: the task is free again for who takes it."
      of.question = asked and w.question or nil
    end
  end
  group("needs", "Needs you", asks)
  for _, p in ipairs(order) do
    group("look " .. p.id, several and p.name or "To look at", reviews[p.id])
  end

  rows = {}
  for _, p in ipairs(s.projects) do
    for _, c in ipairs(p.status.claims or {}) do
      if not c.lapsed then
        local at = s.where[c.session]
        local row = {
          id = id("claim", p, c.task),
          mark = at and MARKS[at.state] or "quiet",
          title = cut(c.title, TITLE),
          detail = cut(said(project(p), c.subagent or c.executor,
            alias(c.task), not at and "in no pane here"), TEXT),
          value = view.age(c.silentSeconds),
        }
        rows[#rows + 1] = row
        about[row.id] = {title = c.title, of = p,
          said = said(p.name, alias(c.task),
            c.executor and "held by " .. c.executor, c.subagent,
            "last heard " .. ago(c.silentSeconds)),
          text = not at and "Its agent is in no pane of this termi." or nil,
          button = at and {title = "Go to its pane", on = s.act.pane(at.pane)}}
      end
    end
  end
  group("work", "At work", rows)

  for _, p in ipairs(s.projects) do
    rows = {}
    for i, t in ipairs(p.status.front or {}) do
      if i > READY then break end
      local row = {id = id("ready", p, t.id), icon = "plus",
        title = cut(t.title, TITLE), detail = t.alias or nil}
      rows[i] = row
      about[row.id] = {title = t.title, of = p,
        said = said(p.name, t.alias, "ready to be taken"),
        button = {title = "Start an agent", on = s.act.start(p, t.id)}}
    end
    group("ready " .. p.id, several and "Ready in " .. p.name or "Ready", rows,
      {count = p.status.frontTotal, folded = several})
  end

  rows = {}
  for _, p in ipairs(s.projects) do
    for i, r in ipairs(p.resources or {}) do
      local h = r.holder
      local held = h and (h.alias or h.title)
      local at = h and s.where[h.session]
      local row = {
        -- two long names may be cut to one: the place tells them apart
        id = id("resource", p, h and h.task or "-", i, cut(r.resource, 30)),
        mark = h and "busy" or "quiet",
        title = r.resource,
        detail = cut(said(project(p), held or "free"), TEXT),
      }
      rows[#rows + 1] = row
      about[row.id] = {title = r.resource, of = p,
        said = said(p.name, held and "held by " .. held or "held by nobody"),
        button = at and {title = "Go to its pane", on = s.act.pane(at.pane)}}
    end
  end
  group("once", "One at a time", rows, {folded = several})

  fit(groups, {"problems", "needs", "work", "look", "once", "ready"})
  return groups, about
end

-- what a person may do with a review, at the foot of it
local function verdict(s, of, got)
  if got.doing then return ui.foot{ui.text{got.doing, id = "doing"}} end
  local p, r = of.of, of.review
  local may = got.may
  local back = ui.button{"Send back…", id = "back " .. of.task,
    person = true, on = s.act.back(p, r)}
  if may and not may.mayAccept then
    local after = may.acceptAfter
    if type(after) == "table" and after.id then
      local before = view.name(s.names, after.id, after.alias or "another task")
      local w = {kind = "review", project = p, task = after.id}
      local here = s.rows[view.row(w)]
      local buttons = {back}
      if here then
        table.insert(buttons, 1, ui.button{"Go to " .. cut(before, 18),
          id = "go", primary = true, on = s.act.lead(view.row(w))})
      end
      return ui.foot{
        ui.text{"Can be accepted after " .. plain(before), id = "after"},
        ui.row(buttons)}
    end
    return ui.foot{
      ui.text{may.refusal == "HUMAN_ACCEPTS"
        and "tm takes the verdict here only in tm itself."
        or "tm does not let it be accepted here: "
          .. plain(tostring(may.refusal)) .. ".", id = "after"},
      ui.row{ui.button{"Open tm", id = "tm", primary = true,
        on = s.act.open(p)}}}
  end
  local looked = view.looked(s.looked, r)
  local some = looked and looked.seen > 0
  local accept = ui.button{"Accept", id = "accept " .. of.task, person = true,
    primary = some or #of.commits == 0 or nil, on = s.act.accept(p, r)}
  if some then
    return ui.foot{
      ui.text{said(looked.seen .. " of "
        .. many(looked.files, "file", "files") .. " looked at",
        looked.hidden > 0
          and many(looked.hidden, "commit", "commits") .. " not listed"),
        id = "seen", quiet = true},
      ui.row{accept, back}}
  end
  if #of.commits == 0 then return ui.foot{ui.row{accept, back}} end
  return ui.foot{ui.row{ui.button{"Look at changes", id = "look",
    primary = true, opens = "work " .. of.task}, accept, back}}
end

-- what is said of the row the person stands on
local function beside(s, of)
  local parts = {
    ui.row{
      ui.text{"### " .. plain(cut(of.title, 400)), id = "about"},
      ui.button{"Open tm", id = "open", icon = "external", bare = true,
        on = s.act.open(of.of)}},
    of.said and ui.text{plain(of.said), id = "said", quiet = true} or nil,
  }
  local function add(part) parts[#parts + 1] = part end

  if of.review then
    local got = s.about[of.task] or {}
    local looked = view.looked(s.looked, of.review)
    local text = got.why and "What was done could not be read: "
        .. plain(got.why)
      or not got.text and "Reading what was done…"
      or got.text ~= "" and got.text
      or "Nothing was written of what was done."
    -- once the files are read, they are what is looked at
    add(ui.section{"What was done", id = "done", 
      folded = looked and looked.seen > 0 or nil,
      ui.text{text, id = "done-text"}})
    if #of.commits > 0 then
      add(ui.changes{id = "work " .. of.task, folders = s.folders(of.of),
        commits = {table.unpack(of.commits, 1, COMMITS)},
        seen = s.act.seen(of.of, of.review)})
      if #of.commits > COMMITS then
        add(ui.text{#of.commits - COMMITS .. " more commits are not listed: "
          .. "see them in tm.", id = "most"})
      end
    else
      add(ui.text{"It was handed over with no commit.", id = "most"})
    end
    add(verdict(s, of, got))
    return parts
  end

  if of.text then add(ui.text{plain(cut(of.text, 4000)), id = "more"}) end
  if of.question then
    add(ui.field{"Your answer", id = "answer " .. of.question, lines = 4,
      submit = "Answer", person = true, value = s.drafts[of.question],
      on = s.act.answer(of.of, of.task, of.question)})
  elseif of.button then
    add(ui.row{ui.button{of.button.title, id = "do", primary = true,
      on = of.button.on}})
  end
  return parts
end

local function nothing(s)
  if not s.read then
    return "Reading tm…"
  elseif s.broken then
    return "**tm cannot be run**\n\n" .. plain(s.broken)
  elseif #s.projects == 0 then
    return "**No project of tm**\n\nNone of the folders of the panes is in one."
  end
  return "**Nothing waits**\n\nand nobody is at work."
end

function view.panel(s)
  local groups, about = listed(s)
  s.rows = about
  local work, ready = 0, 0
  for _, p in ipairs(s.projects) do
    for _, c in ipairs(p.status.claims or {}) do
      if not c.lapsed then work = work + 1 end
    end
    ready = ready + (p.status.frontTotal or 0)
  end
  local parts = {head = {count = #view.waiting(s.projects)}}
  if #groups == 0 then
    parts[1] = ui.text{nothing(s), id = "nothing"}
    return parts
  end
  local note = said(work > 0 and work .. " at work",
    ready > 0 and ready .. " ready")
  -- the first one until the list has said where the person stands, which it
  -- does also where that row has gone
  local of = s.at and about[s.at] or about[groups[1].rows[1].id]
  parts[1] = ui.row{id = "all", apart = true, back = "tm",
    ui.list{id = "tasks", find = true, groups = groups, chosen = s.act.chosen,
      note = note ~= "" and note or nil, at = s.to},
    ui.column(of and beside(s, of) or {}),
  }
  return parts
end

-- nil where there is nothing to say
function view.status(projects)
  local n = {review = 0, question = 0, lapsed = 0}
  for _, w in ipairs(view.waiting(projects)) do n[w.kind] = n[w.kind] + 1 end
  local work = 0
  for _, p in ipairs(projects) do work = work + #(p.status.claims or {}) end
  work = work - n.lapsed

  local says = {}
  if n.review > 0 then says[#says + 1] = n.review .. " to look at" end
  if n.question > 0 then
    says[#says + 1] = many(n.question, "asks", "ask")
  end
  if n.lapsed > 0 then says[#says + 1] = n.lapsed .. " ran out" end
  local tip = work > 0 and many(work, "task", "tasks") .. " at work" or nil
  if #says > 0 then
    return {text = table.concat(says, ", "), tone = "waits",
      tooltip = tip}
  end
  if work > 0 then
    return {text = work .. " at work", tone = "quiet"}
  end
  return nil
end

-- the badge of each pane whose agent holds a task: its own before those of
-- its subagents, and how many more
function view.badges(projects, names, where)
  local held = {}
  for _, p in ipairs(projects) do
    for _, c in ipairs(p.status.claims or {}) do
      local at = where[c.session]
      if at then
        local of = held[at.pane] or {more = -1}
        held[at.pane] = of
        of.more = of.more + 1
        if not of.first or (of.first.subagent and not c.subagent) then
          of.first, of.project = c, p.id
        end
      end
    end
  end
  local badges, owners = {}, {}
  for pane, of in pairs(held) do
    owners[pane] = of.project
    local more = of.more > 0 and " +" .. of.more or ""
    local name = view.name(names, of.first.task, of.first.title)
    badges[pane] = {
      text = cut(name, 24 - #more) .. more,
      tone = of.first.lapsed and "waits" or "quiet",
      action = "open",
    }
  end
  return badges, owners
end

return view
