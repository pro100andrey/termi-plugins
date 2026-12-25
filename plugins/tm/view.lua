-- What the readings of tm come to, as the places of termi have it. Nothing is
-- asked or run here.
--
-- A project is {id, name, status, resources}, `status` as `tm --json status`
-- has it. `names` gives the alias of a task by its id, `where` the pane of an
-- agent by the id of its session.
local view = {}

-- the ready tasks of one project that are listed
local READY = 8

local MARKS = {blocked = "waits", error = "bad", working = "busy"}

local function cut(text, most)
  local ends = utf8.offset(text, most + 1)
  return ends and text:sub(1, utf8.offset(text, most) - 1) .. "…" or text
end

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
      if hash and #hash >= 7 and #hash <= 64 and not named[hash] then
        named[hash] = true
        found[#found + 1] = hash:lower()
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

local SAYS = {review = "to be looked at", lapsed = "its claim ran out"}

function view.said(wait)
  return SAYS[wait.kind] or wait.text or "asks"
end

function view.panel(projects, names, where)
  local many_projects = #projects > 1
  local function about(p, text)
    return many_projects and p.name .. ": " .. text or text
  end

  local needs, work, once, sections = {}, {}, {}, {}
  for _, w in ipairs(view.waiting(projects)) do
    local review = w.kind == "review"
    needs[#needs + 1] = {
      id = id(w.kind, w.project, w.task, w.question),
      mark = "waits",
      title = view.name(names, w.task, w.title),
      detail = about(w.project, view.said(w)),
      text = w.title,
      value = view.age(w.age),
      action = review and "look" or "open",
      button = review and {title = "Open tm", action = "open"} or nil,
    }
  end

  local ready = 0
  for _, p in ipairs(projects) do
    for _, c in ipairs(p.status.claims or {}) do
      if not c.lapsed then
        local at = where[c.session]
        local sub = c.subagent and c.subagent .. ", " or ""
        work[#work + 1] = {
          id = id("claim", p, c.task),
          mark = at and MARKS[at.state] or "quiet",
          title = view.name(names, c.task, c.title),
          detail = about(p, sub .. (at and c.title or "in no pane here")),
          text = c.title,
          value = view.age(c.silentSeconds),
          action = at and "go" or "open",
        }
      end
    end
    for _, r in ipairs(p.resources or {}) do
      local h = r.holder
      once[#once + 1] = {
        id = id("resource", p, h and h.task or "-", cut(r.resource, 40)),
        mark = h and "busy" or "quiet",
        title = r.resource,
        detail = about(p, h and (h.alias or h.title) or "free"),
        action = h and where[h.session] and "go" or nil,
      }
    end
    ready = ready + (p.status.frontTotal or 0)
  end

  local function section(key, title, rows, count)
    if #rows > 0 then
      sections[#sections + 1] =
        {id = key, title = title, rows = rows, count = count or #rows}
    end
  end
  section("needs", "Needs you", needs)
  section("work", "At work", work)
  for _, p in ipairs(projects) do
    local rows = {}
    for i, t in ipairs(p.status.front or {}) do
      if i > READY then break end
      rows[i] = {
        id = id("ready", p, t.id),
        icon = "plus",
        title = t.alias or t.title,
        detail = t.title,
        text = t.title,
        action = "start",
      }
    end
    local title = many_projects and "Ready in " .. p.name or "Ready"
    section("ready " .. p.id, title, rows, p.status.frontTotal)
  end
  section("once", "One at a time", once)

  if #sections == 0 then
    sections[1] = {id = "none", title = "Nothing here", rows = {{
      id = "none", mark = "quiet",
      title = #projects == 0 and "No project of tm" or "Nothing waits",
      detail = #projects == 0 and "in the folders of the panes"
        or "and nobody is at work",
    }}}
  end
  return {
    head = {
      title = many_projects and many(#projects, "project", "projects")
        or projects[1] and projects[1].name or "tm",
      left = #work > 0 and #work .. " at work" or nil,
      right = ready > 0 and ready .. " ready" or nil,
    },
    sections = sections,
  }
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
          of.first = c
        end
      end
    end
  end
  local badges = {}
  for pane, of in pairs(held) do
    local more = of.more > 0 and " +" .. of.more or ""
    local name = view.name(names, of.first.task, of.first.title)
    badges[pane] = {
      text = cut(name, 24 - #more) .. more,
      tone = of.first.lapsed and "waits" or "quiet",
      action = "open",
    }
  end
  return badges
end

return view
