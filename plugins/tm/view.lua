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
-- the commits of one review that are listed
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

-- the commits that a review was handed over with: {hash, label}
function view.commits(review)
  local found, named = {}, {}
  for _, d in ipairs(review.deliverables or {}) do
    if d.kind == "git_commit" or d.kind == "commit" then
      local hash = (d.reference or ""):match("^%x+")
      if hash and #hash >= 7 and #hash <= 64 and not named[hash] then
        named[hash] = true
        local label = type(d.label) == "string" and d.label ~= "" and d.label
        found[#found + 1] = {hash = hash:lower(), label = label or nil}
      end
    end
  end
  return found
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
-- at all, `at` the row the person stands on, `handed` what a review was handed
-- over with, by its task: {text} or {why}, `read` whether tm was read at all
-- yet, and `act` what a press does.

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
  local function open(p)
    return {title = "Open tm", on = s.act.open(p)}
  end

  local rows = {}
  for i, p in ipairs(s.failed) do
    local row = {id = id("problem", p, "-"), mark = "bad",
      title = p.name .. ": not read", detail = cut(p.problem, TEXT),
      action = "open"}
    rows[i] = row
    about[row.id] = {title = row.title, facts = {}, text = p.problem,
      buttons = {open(p)}}
  end
  group("problems", "Not read", rows)

  local asks, reviews = {}, {}
  for _, w in ipairs(view.waiting(s.projects)) do
    local p = w.project
    local row = {id = id(w.kind, p, w.task, w.question), value = view.age(w.age)}
    local of = {project = p.name, alias = alias(w.task), buttons = {open(p)}}
    about[row.id] = of
    if w.kind == "review" then
      local r = w.review
      local n = #view.commits(r)
      row.title = cut(w.title, TITLE)
      row.detail = cut(said(r.submittedBy,
        n == 0 and "no commit" or many(n, "commit", "commits"),
        alias(w.task)), TEXT)
      row.action = "look"
      reviews[p.id] = reviews[p.id] or {}
      table.insert(reviews[p.id], row)
      of.title, of.review, of.task, of.of = w.title, r, w.task, p
      of.facts = {{"Handed over", said(r.submittedBy and "by "
        .. r.submittedBy, ago(w.age))}}
      if (r.priorComments or 0) > 0 then
        of.facts[2] = {"Sent back before", many(r.priorComments,
          "comment", "comments")}
      end
    else
      local asked = w.kind == "question"
      row.mark = "waits"
      row.title = cut(asked and w.text or w.title, TITLE)
      row.detail = cut(said(asked and "asks" or "its claim ran out",
        project(p), alias(w.task)), TEXT)
      row.action = "open"
      asks[#asks + 1] = row
      of.title = asked and w.text or w.title
      of.facts = asked
        and {{"Asked", ago(w.age)}, {"Task", w.title}}
        or {{"Claim", "ran out, silent for " .. view.age(w.age)}}
      of.text = asked and "The answer is given in tm."
        or "The task is free again for who takes it."
    end
  end
  group("needs", "Needs you", asks)
  for _, p in ipairs(s.projects) do
    group("look " .. p.id, several and p.name or "To look at",
      reviews[p.id] or {})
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
          action = at and "go" or "open",
        }
        rows[#rows + 1] = row
        about[row.id] = {title = c.title, project = p.name,
          alias = alias(c.task),
          facts = {{"Held", said(c.executor and "by " .. c.executor,
              c.subagent)},
            {"Last heard", ago(c.silentSeconds)},
            {"Pane", at and "in this termi" or "none here"}},
          buttons = {at and {title = "Go to its pane",
            on = s.act.pane(at.pane)} or open(p), at and open(p)}}
      end
    end
  end
  group("work", "At work", rows)

  for _, p in ipairs(s.projects) do
    rows = {}
    for i, t in ipairs(p.status.front or {}) do
      if i > READY then break end
      local row = {id = id("ready", p, t.id), icon = "plus",
        title = cut(t.title, TITLE), detail = t.alias or nil,
        action = "start"}
      rows[i] = row
      about[row.id] = {title = t.title, project = p.name, alias = t.alias,
        facts = {{"Waits for", "somebody to take it"}},
        buttons = {{title = "Start an agent", on = s.act.start(p, t.id)},
          open(p)}}
    end
    group("ready " .. p.id, several and "Ready in " .. p.name or "Ready", rows,
      {count = p.status.frontTotal, folded = several})
  end

  rows = {}
  for _, p in ipairs(s.projects) do
    for i, r in ipairs(p.resources or {}) do
      local h = r.holder
      local held = h and (h.alias or h.title)
      local row = {
        -- two long names may be cut to one: the place tells them apart
        id = id("resource", p, h and h.task or "-", i, cut(r.resource, 30)),
        mark = h and "busy" or "quiet",
        title = r.resource,
        detail = cut(said(project(p), held or "free"), TEXT),
        action = h and s.where[h.session] and "go" or nil,
      }
      rows[#rows + 1] = row
      about[row.id] = {title = r.resource, project = p.name,
        facts = {{"Held", held and "by " .. held or "by nobody"}},
        buttons = {open(p)}}
    end
  end
  group("once", "One at a time", rows, {folded = several})

  fit(groups, {"problems", "needs", "work", "look", "once", "ready"})
  return groups, about
end

-- what is said of the row the person stands on
local function beside(s, of)
  local lines = {}
  for i, f in ipairs(of.facts) do
    lines[i] = f[1] .. ": **" .. plain(cut(f[2], 200)) .. "**"
  end
  local parts = {
    ui.text{"### " .. plain(cut(of.title, 400)) .. "\n\n"
      .. plain(said(of.project, of.alias)), id = "about"},
  }
  if #lines > 0 then
    parts[#parts + 1] = ui.text{table.concat(lines, "  \n"), id = "facts"}
  end

  local buttons, commits = {}, of.review and view.commits(of.review) or {}
  if #commits > 0 then
    buttons[1] = ui.button{"Look at the changes", id = "changes",
      primary = true, on = s.act.commit(of.of, commits[1])}
  end
  for _, b in ipairs(of.buttons) do
    if b then
      buttons[#buttons + 1] = ui.button{b.title, id = "do " .. b.title,
        primary = #buttons == 0, on = b.on}
    end
  end
  parts[#parts + 1] = ui.row(buttons)

  if of.review then
    local got = s.handed[of.task]
    local text = not got and "Reading what was done…"
      or got.why and "What was done could not be read: " .. plain(got.why)
      or got.text ~= "" and got.text
      or "Nothing was written of what was done."
    parts[#parts + 1] = ui.section{"What was done", id = "done",
      ui.text{text, id = "done-text"}}
    if #commits > 0 then
      local rows = {}
      for i, c in ipairs(commits) do
        if i > COMMITS then break end
        rows[i] = {id = c.hash, icon = "commits", title = c.hash:sub(1, 8),
          detail = c.label and cut(c.label, TEXT)
            or #commits > 1 and "commit " .. i .. " of " .. #commits or nil,
          on = s.act.commit(of.of, c)}
      end
      parts[#parts + 1] = ui.section{"Commits", id = "commits",
        count = #commits, ui.list{id = "commit-rows", rows = rows}}
    end
  elseif of.text then
    parts[#parts + 1] = ui.text{plain(cut(of.text, 2000)), id = "more"}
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
  local work, ready = 0, 0
  for _, p in ipairs(s.projects) do
    for _, c in ipairs(p.status.claims or {}) do
      if not c.lapsed then work = work + 1 end
    end
    ready = ready + (p.status.frontTotal or 0)
  end
  local parts = {
    head = {
      title = #s.projects > 1 and many(#s.projects, "project", "projects")
        or s.projects[1] and s.projects[1].name or "tm",
      count = #view.waiting(s.projects),
      left = work > 0 and work .. " at work" or nil,
      right = ready > 0 and ready .. " ready" or nil,
    },
  }
  if #groups == 0 then
    parts[1] = ui.text{nothing(s), id = "nothing"}
    return parts
  end
  -- the first one until the list has said where the person stands, which it
  -- does also where that row has gone
  local of = s.at and about[s.at] or about[groups[1].rows[1].id]
  parts[1] = ui.row{id = "all",
    ui.list{id = "tasks", find = true, groups = groups, chosen = s.act.chosen},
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
