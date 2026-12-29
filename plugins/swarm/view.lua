-- The panel of the plugin, made of the state of the swarm and of nothing else.
-- `act` has what a press does: a function, or the name of an action.
local board = require("board")
local rules = require("rules")

local ui = host.ui
local M = {}

-- the role of a member, as the small icon after its name
local SIGNS = {leader = {icon = "leader", label = "leader"},
  worker = {icon = "worker", label = "worker"},
  verifier = {icon = "shield", label = "verifier"}}
-- of a text that may be marked up, as a row shows it: rows draw no markup
local function first_line(text, max)
  return board.clean((text or ""):match("[^\n]*"):gsub("`", ""), max or 120)
end

-- the open question of a member, the oldest
local function asks(s, name)
  for _, q in ipairs(board.open_questions(s)) do
    if q.from == name then return q end
  end
end

local function count(s, state)
  local n = 0
  for _, t in ipairs(s.tasks) do
    if t.state == state then n = n + 1 end
  end
  return n
end

-- the name of a model without who provides it; the whole is in its pane
local function short(model)
  return model:match("[^/]+$") or model
end

-- what a member is at, in a few words, and the tone of it
local function line(s, cfg, m)
  local t = m.task and rules.task(s, m.task)
  if m.status == "gone" then return "Gone", "bad" end
  if m.status == "closed" then
    return t and t.state == "passed" and t.title .. ", passed" or "Closed",
      t and t.state == "passed" and "good" or "quiet"
  end
  if asks(s, m.name) then
    return "Asks you", "waits"
  end
  if m.failed then return "Stopped with an error", "bad" end
  if m.state == "blocked" then return "Waits for you in its pane", "waits" end
  local busy = rules.busy(m)
  if not busy and (#m.inbox > 0 or m.status == "wanted")
    and not rules.turn_free(s, cfg, m) then
    return "Its turn comes after another’s", "quiet"
  end
  if m.role == "leader" then
    if busy then
      return #s.tasks == 0 and "Divides the goal" or "At work", "busy"
    end
    return "Waits for results", "quiet"
  end
  if m.role == "verifier" then
    for _, x in ipairs(s.tasks) do
      if x.state == "checking" then return "Checks " .. x.name, "busy" end
    end
    return "Free", "quiet"
  end
  if busy then return t.title, "busy" end
  if t.state == "working" then return t.title .. ", waits", "quiet" end
  return t.title .. ", " .. (t.state == "checking" and "being checked"
    or "done"), "good"
end

local SAID = {queued = "Next", working = "At work", checking = "Being checked",
  ready = "The leader looks", passed = "Passed", lost = "Its worker is gone"}
local TONE = {queued = "quiet", working = "busy", checking = "busy",
  ready = "busy", passed = "good", lost = "bad"}

local function task_rows(s, act)
  local rows, asked = {}, {}
  for _, q in ipairs(board.open_questions(s)) do
    if q.about then asked[q.about] = true end
  end
  for _, t in ipairs(s.tasks) do
    local said = SAID[t.state]
    if t.state == "queued" then
      for _, name in ipairs(t.after or {}) do
        local other = rules.task(s, name)
        if other and other.state ~= "passed" then
          said = "Waits for " .. other.name
          break
        end
      end
    end
    local where = t.worktree
    -- one that waits has a row of one line, where its name would leave no
    -- room for its title
    local who = t.state == "queued" and "" or t.name .. " · "
    rows[#rows + 1] = {id = t.name, title = t.title,
      mark = asked[t.name] and "waits" or TONE[t.state],
      detail = who .. said
        .. (t.summary and " · " .. first_line(t.summary) or ""),
      button = where and {title = "Look at",
        on = function() act.look(where) end} or nil}
  end
  return rows
end

local function member_rows(s, cfg, now, act)
  local rows = {}
  for _, m in ipairs(s.members) do
    local said, tone = line(s, cfg, m)
    local pane = m.pane
    if m.model then said = said .. " · " .. short(m.model) end
    rows[#rows + 1] = {id = m.name, title = m.name, detail = said,
      mark = tone, icon = "program:" .. m.agent, sign = SIGNS[m.role],
      value = m.since and rules.busy(m)
        and math.floor((now - m.since) / 60) .. "m" or nil,
      on = pane and function() act.show(pane) end or nil}
  end
  return rows
end

-- with no state: a post says who wrote it and their role, and the state of a
-- member is in the list of members
local function people(s)
  local out = {}
  for i, m in ipairs(s.members) do
    out[i] = {id = m.name, name = m.name, icon = "program:" .. m.agent,
      colour = "c" .. (i - 1) % 8 + 1}
  end
  out[#out + 1] = {id = "swarm", name = "swarm", icon = "swarm"}
  return out
end

-- a question is answered above the board; here is what it was, and what the
-- person said
local function posts(s)
  local out = {}
  for i, p in ipairs(s.posts) do
    local writer = rules.member(s, p.from)
    out[i] = {id = p.id, from = p.from, to = p.to, at = p.at,
      text = p.ask and p.answered
        and p.text .. "\n\n*Answered: " .. p.answered .. "*" or p.text,
      sign = writer and SIGNS[writer.role],
      mark = p.ask and not p.answered and s.status == "running" and "waits"
        or nil}
  end
  return out
end

-- the members are the nodes, the leader first and new ones at the end, so
-- that none moves; a post is an edge to each it names
local function graph(s, cfg, act)
  local nodes, known, edges = {}, {}, {}
  for i, m in ipairs(s.members) do
    local said, tone = line(s, cfg, m)
    local pane = m.pane
    known[m.name] = true
    nodes[i] = {id = m.name, title = m.name, detail = first_line(said, 60),
      icon = "program:" .. m.agent, mark = tone,
      on = pane and function() act.show(pane) end or nil}
  end
  for _, p in ipairs(s.posts) do
    local to = {}
    for _, name in ipairs(p.to or {}) do
      if known[name] then to[#to + 1] = name end
    end
    if known[p.from] and to[1] then
      edges[#edges + 1] = {from = p.from, to = to, at = p.at}
    end
  end
  return ui.graph{id = "team", play = true, nodes = nodes, edges = edges}
end

-- what waits for the person: the questions with their answers, and agents that
-- stopped or ask in a pane. It is the one place where they answer, whatever
-- tab is open below
local function needs(s, act)
  local out = {}
  if s.status == "running" then
    for _, q in ipairs(board.open_questions(s)) do
      local buttons = {ui.text{"**" .. q.from .. " asks**  \n" .. q.text,
        id = "ask " .. q.id}}
      for i, answer in ipairs(q.answers) do
        buttons[#buttons + 1] = ui.button{answer, id = "q" .. q.id .. " " .. i,
          primary = i == 1, person = true,
          on = function() act.answer(q.id, answer) end}
      end
      local t = q.about and rules.task(s, q.about)
      if t and t.worktree then
        table.insert(buttons, 3, ui.button{"Look at", id = "look " .. q.id,
          on = function() act.look(t.worktree) end})
      end
      out[#out + 1] = ui.row(buttons)
    end
  end
  local rows = {}
  for _, m in ipairs(s.members) do
    local pane = m.pane
    if m.failed and s.status == "running" then
      rows[#rows + 1] = {id = "f" .. m.name, title = m.name
        .. " stopped with an error", detail = m.model
        and "Its model is " .. m.model
        or "It has the default model of its agent", mark = "bad",
        on = function() act.show(pane) end,
        button = {title = "Try again", on = function() act.again(m.name) end}}
    elseif m.status == "here" and m.state == "blocked" then
      rows[#rows + 1] = {id = "b" .. m.name, title = m.name .. " waits",
        detail = "It asks something in its pane", mark = "waits",
        button = {title = "Show", on = function() act.show(pane) end}}
    end
  end
  local all = #out + #rows
  if rows[1] then out[#out + 1] = ui.list{id = "waiting", rows = rows} end
  return all > 0 and ui.section{"Needs you", id = "needs", count = all,
    table.unpack(out)}, all
end

local function empty(act)
  return {
    ui.text("Several coding agents on one goal. A **leader** divides it, "
      .. "**workers** do the parts, each in a worktree of its own, and you "
      .. "see who wrote what to whom."),
    ui.button{"Start a swarm…", id = "start", primary = true,
      on = act.start},
  }
end

local function drawn(s, cfg, now, act)
  local passed, all = count(s, "passed"), #s.tasks
  local right = s.status == "stopped" and "stopped"
    or math.floor(math.max(0, now - s.began) / 60) .. " min"
  if all > 0 then right = passed .. " of " .. all .. ", " .. right end
  local asked, waiting = needs(s, act)
  local here = 0
  for _, m in ipairs(s.members) do
    if m.status == "here" or m.status == "starting" then here = here + 1 end
  end
  local running = s.status == "running"
  return {
    -- a question has a mark at the post, the member and the task: it is one
    head = {title = first_line(s.goal, 60), count = waiting,
      progress = all > 0 and passed / all or 0, right = right},
    people = people(s),
    asked,
    -- columns where the panel has the width, tabs where it has not
    ui.tabs{
      beside = true,
      ui.tab{"Board", id = "board-tab", count = #s.posts,
        ui.feed{id = "board", find = true, older = s.older,
          posts = posts(s)},
        running and ui.field{id = "say",
          hint = "Write to the leader, or @name", submit = "Send",
          on = act.say},
      },
      ui.tab{"Members", id = "members-tab", count = here,
        ui.list{id = "members", rows = member_rows(s, cfg, now, act)},
        all > 0 and ui.section{"Tasks", id = "tasks", count = all,
          ui.list{id = "task-rows", rows = task_rows(s, act)}},
        ui.section{"Graph", id = "graph", count = #s.posts, folded = true,
          graph(s, cfg, act),
          ui.text{"Who wrote to whom, thicker with each post.",
            id = "legend"}},
        ui.text{rules.budget(s, cfg, s.ended or now), id = "budget"},
        running
          and ui.button{"Stop the swarm", id = "stop", on = act.stop}
          or ui.button{"Start a swarm…", id = "start", primary = true,
            on = act.start},
      },
    },
  }
end

function M.panel(s, cfg, now, act)
  return s and drawn(s, cfg, now, act) or empty(act)
end

return M
