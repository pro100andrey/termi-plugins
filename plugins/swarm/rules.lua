-- The rules of a swarm: who is given what next, what a turn that ended
-- means, the limits, and what is done when an agent is gone. All of it is
-- about one table, the state of the swarm; it asks no `host` anything, and
-- what is to be done outside is said by `next`, one thing at a time.
--
-- s = {n, goal, cwd, session, began, status = "running" or "stopped",
--      who = {leader, worker, verifier or nil}, each {agent, model or nil},
--      members, tasks, posts, last_post,
--      pairs, shut, notices, used = {starts, turns}}
-- member = {name, role, agent, model, status, pane, turn, state, inbox,
--      flight, failed, task}. model: nil for the agent's own default. status:
--      "wanted" (to be started), "starting", "here", "gone", "closed". flight:
--      what it was given and has not ended its turn over. failed: that turn
--      ended in an error.
-- task = {name, title, words, after, state, branch, worktree, done, summary}.
--      state: "queued", "working", "checking", "ready" (the leader has it),
--      "passed", "lost" (its worker is gone).
local board = require("board")

local M = {}

M.RETRY = 60 -- seconds before a start that termi refused is tried again
M.NEAR = 0.8 -- of a budget, where the person is told

function M.new(given)
  local s = {n = given.n, goal = given.goal, cwd = given.cwd,
    session = given.session, began = given.now, status = "running",
    who = given.who, members = {}, tasks = {}, posts = {},
    last_post = 0, pairs = {}, shut = {}, notices = {},
    used = {starts = 0, turns = 0}}
  M.join(s, "leader", "leader")
  return s
end

-- a member of that name, new or anew in its place
function M.join(s, name, role)
  local who = s.who[role]
  local m = {name = name, role = role, agent = who.agent, model = who.model,
    status = "wanted", turn = 0, inbox = {}}
  for i, old in ipairs(s.members) do
    if old.name == name then
      m.inbox, s.members[i] = old.inbox, m
      return m
    end
  end
  s.members[#s.members + 1] = m
  return m
end

function M.member(s, name)
  for _, m in ipairs(s.members) do
    if m.name == name then return m end
  end
end

function M.by_pane(s, pane, tag)
  for _, m in ipairs(s.members) do
    if m.pane == pane then return m end
  end
  -- it may speak before the call that started it has said its pane
  for _, m in ipairs(s.members) do
    if m.status == "starting" and tag == M.tag(s, m) then return m end
  end
end

-- what its pane is marked with: agents of a swarm before this one may be there
-- still, with the same names
function M.tag(s, m)
  return s.n .. ":" .. m.name
end

function M.task(s, name)
  for _, t in ipairs(s.tasks) do
    if t.name == name then return t end
  end
end

local function here(m)
  return m.status == "here" or m.status == "starting"
end

-- a turn of it runs, or one is about to. A blocked one keeps its turn: once
-- it is answered it goes on
function M.busy(m)
  return here(m) and (m.status == "starting" or m.flight ~= nil
    or m.state == "working" or m.state == "blocked")
end

-- whether two use one model, as far as it can be told: which one an agent
-- opens by itself is not known
local function alike(a, b)
  return a.agent == b.agent
    and (a.model == b.model or a.model == nil or b.model == nil)
end

-- REQ-AGT-186, 197: one by one, those of the workers' agent and model take
-- turns. A leader or a verifier of another is not waited for
function M.turn_free(s, cfg, m)
  if not cfg.one_by_one or not alike(m, s.who.worker) then return true end
  for _, other in ipairs(s.members) do
    if other ~= m and alike(other, m) and M.busy(other) then
      return false
    end
  end
  return true
end

-- ----------------------------------------------------------- the budget --

-- never less than none: a clock may be set back
local function minutes(s, now) return math.max(0, now - s.began) / 60 end

-- which limits are used to at least that part, as words
local function reached(s, cfg, now, part)
  local said = {}
  if minutes(s, now) >= cfg.minutes * part then said[#said + 1] = "time" end
  if s.used.starts >= cfg.starts * part then said[#said + 1] = "starts" end
  if s.used.turns >= cfg.turns * part then said[#said + 1] = "turns" end
  return said
end

function M.spent(s, cfg, now)
  return reached(s, cfg, now, 1)[1]
end

function M.budget(s, cfg, now)
  return ("%d of %d min, %d of %d starts, %d of %d turns"):format(
    math.floor(minutes(s, now)), cfg.minutes, s.used.starts, cfg.starts,
    s.used.turns, cfg.turns)
end

-- says once that a limit is near, and once that it is at its end
function M.watch(s, cfg, now)
  if s.status ~= "running" then return end
  local spent = M.spent(s, cfg, now)
  if spent then
    if s.told_end then return end
    s.told_end, s.told_near = true, true
    board.notice(s, "The swarm’s budget is at its end",
      M.budget(s, cfg, now) .. ". Nothing new is started; raise it in the "
      .. "settings of Swarm to go on.", true)
    M.say(s, "leader", "The budget of the swarm is at its end (" .. spent
      .. "): no more tasks are started. Take the results that come, then "
      .. "sum up for the person.")
  else
    s.told_end = nil
    if not s.told_near and reached(s, cfg, now, M.NEAR)[1] then
      s.told_near = true
      board.notice(s, "The swarm’s budget is near its end",
        M.budget(s, cfg, now))
    end
  end
end

-- when something may be due with no event to bring it: seconds from now
function M.due(s, cfg, now)
  if s.status ~= "running" then return nil end
  local at
  local function by(time)
    if time and time > now and (not at or time < at) then at = time end
  end
  local waits = false
  for _, m in ipairs(s.members) do
    if M.busy(m) or #m.inbox > 0 then waits = true end
    by(#m.inbox > 0 and m.hold or nil)
  end
  for _, t in ipairs(s.tasks) do
    if t.state == "queued" then waits = true; by(s.hold) end
  end
  -- with nobody at work and nothing waiting the plugin may sleep
  if not waits then return nil end
  by(s.began + cfg.minutes * 60 * M.NEAR)
  by(s.began + cfg.minutes * 60)
  return at and at - now
end

-- ------------------------------------------------------------ the mail --

local function deliver(s, name, id)
  local m = M.member(s, name)
  if m then
    m.inbox[#m.inbox + 1] = id
  else
    -- a task that waits has its mail with its first words
    local t = M.task(s, name)
    if t then
      t.mail = t.mail or {}
      t.mail[#t.mail + 1] = id
    end
  end
end

-- a word of the swarm itself to one member, not shown on the board
function M.say(s, name, text)
  local m = M.member(s, name)
  if m then m.inbox[#m.inbox + 1] = {say = text} end
end

-- Puts a post on the board and into the mail of those it names. From the
-- third argument: `kind` and `task` say what the words are about. Returns
-- the post, and true where it was held back: two only answer each other.
function M.post(s, post, now)
  post.at = now
  board.add(s, post)
  local from, to = post.from, post.to
  if from == "you" then
    s.pairs, s.shut = {}, {}
  elseif from ~= "swarm" then
    -- a result reaches the leader whatever was stopped
    local shut = #to == 1 and s.shut[board.pair(from, to[1])]
      and not (post.kind == "done" and to[1] == "leader")
    if shut then return post, true end
    if board.counted(s, from, to) then
      M.question(s, {from = "swarm", about = post.task,
        text = from .. " and " .. to[1] .. " have written " .. board.PAIR
          .. " posts to each other. May they go on?",
        answers = {"Let them go on", "Stop them"},
        ask = {kind = "pair", a = from, b = to[1], held = post.id}}, now)
      return post, true
    end
  end
  for _, name in ipairs(to) do
    if name ~= "you" then deliver(s, name, post.id) end
  end
  return post, false
end

-- a question to the person: its answers are buttons
function M.question(s, q, now)
  local post = board.add(s, {from = q.from, to = {"you"}, text = q.text,
    at = now, answers = q.answers, about = q.about,
    ask = q.ask or {kind = "agent"}})
  board.notice(s, q.from == "swarm" and "The swarm asks you"
    or q.from .. " asks you", q.text, true).question = true
  return post
end

-- the person pressed an answer
function M.answer(s, id, choice, now)
  local q = board.find(s, id)
  if s.status ~= "running" or not q or not q.ask or q.answered then return end
  q.answered = choice
  local ask = q.ask
  if ask.kind == "pair" then
    local key = board.pair(ask.a, ask.b)
    s.pairs[key] = nil
    if choice == q.answers[1] then
      local held = board.find(s, ask.held)
      if held then
        for _, name in ipairs(held.to) do deliver(s, name, held.id) end
      end
      return
    end
    s.shut[key] = true
    for _, name in ipairs{ask.a, ask.b} do
      local m = M.member(s, name)
      local t = m and m.task and M.task(s, m.task)
      M.say(s, name, "The person stopped your exchange with "
        .. (name == ask.a and ask.b or ask.a)
        .. ". Write to each other no more; go on with what you have.")
      if t and t.state == "checking" then
        M.to_leader(s, t, "The person stopped the checking of it.", now)
      end
    end
  elseif ask.kind == "leader" then
    if choice == q.answers[1] then
      local m = M.join(s, "leader", "leader")
      m.again = true
    else
      M.stop(s, false)
    end
  else
    M.post(s, {from = "you", to = {q.from}, kind = "answer",
      text = "Answer to #" .. q.id .. " “" .. board.clean(q.text, 120)
        .. "”: " .. choice}, now)
  end
end

-- ------------------------------------------------------------ the work --

-- the leader has the result now
function M.to_leader(s, t, note, now)
  t.state, t.done = "ready", nil
  M.post(s, {from = "swarm", to = {"leader"}, kind = "done", task = t.name,
    text = note}, now)
end

-- a worker said what it did and its turn ended: the verifier looks, where one
-- is to, else the leader has it
function M.finish(s, cfg, t, now)
  local check = s.who.verifier and not M.spent(s, cfg, now)
    and not s.shut[board.pair(t.name, "verifier")]
  local verifier = M.member(s, "verifier")
  if check and (not verifier or verifier.status == "gone") then
    M.join(s, "verifier", "verifier")
  end
  t.summary, t.done, t.seen = t.done, nil, nil
  t.state = check and "checking" or "ready"
  local to = check and "verifier" or "leader"
  M.post(s, {from = t.name, to = {to}, kind = "done", task = t.name,
    text = t.summary}, now)
end

-- the turn of what it was given came to its end
function M.ended(s, cfg, m, now)
  -- it may be quicker than the call that starts it: what it did is told on
  -- when that has said its worktree
  if m.status == "starting" then
    m.over = true
    return
  end
  local asked = m.asked
  m.asked = nil
  if m.role == "worker" then
    local t = M.task(s, m.task)
    if not t or t.state ~= "working" then return end
    if t.done then
      M.finish(s, cfg, t, now)
    elseif asked or #m.inbox > 0 then
      return -- it waits for an answer
    elseif not m.reminded then
      m.reminded = true
      M.say(s, m.name, "Your turn ended and you did not say whether the "
        .. "task is done. Say {\"done\": \"…\"}, or ask with {\"to\": "
        .. "[\"leader\"], \"text\": \"…\"}.")
    else
      t.done = "(It ended its turn twice and did not say done.)"
      M.finish(s, cfg, t, now)
    end
  elseif m.role == "leader" then
    if #s.tasks > 0 or asked or #m.inbox > 0 then return end
    if not m.reminded then
      m.reminded = true
      M.say(s, m.name, "Your turn ended and you gave out no tasks. Give "
        .. "them with {\"tasks\": […]}, or ask the person.")
    else
      board.notice(s, "The leader gave out no tasks",
        "Look at its pane, or stop the swarm.", true)
    end
  else
    for _, t in ipairs(s.tasks) do
      if t.state == "checking" and t.seen then
        if not m.reminded then
          m.reminded = true
          M.say(s, m.name, "You gave no verdict on " .. t.name
            .. ". Say {\"pass\": \"" .. t.name .. "\"} or {\"back\": \""
            .. t.name .. "\", \"text\": \"…\"}.")
          return
        end
        M.to_leader(s, t, "The verifier gave no verdict: not checked.", now)
      end
    end
  end
end

-- the turn of what it was given ended in an error, as where its model is not
-- there. It keeps what it was given and its turn: to be told more would end
-- the same way. It goes on where the person puts it right in its pane, or
-- with `again`
function M.failed(s, m)
  if not m.flight then return end
  m.failed = true
  -- by the count of its turns alone from here: the message is over
  m.flight.kind, m.flight.turn, m.flight.id = "first", m.turn, nil
  if s.status ~= "running" then return end
  board.notice(s, m.name .. " stopped with an error", (m.model
    and "Its model is " .. m.model or "It has the default model of its agent")
    .. ". Look at its pane: the model may not be there.", true)
end

-- the person says that it is put right
function M.again(s, m)
  if not m.failed then return end
  m.failed, m.flight = nil, nil
  M.say(s, m.name, "Your last turn ended in an error. Go on with what you "
    .. "were given.")
end

-- the agent of a member is no more: it ended, or its pane was closed
function M.gone(s, m, now)
  if m.status ~= "here" and m.status ~= "starting" then return end
  M.requeue(m)
  m.status, m.state, m.pane, m.failed = "gone", nil, nil, nil
  if s.status ~= "running" then return end
  if m.role == "leader" then
    M.question(s, {from = "swarm",
      text = "The leader is gone: its pane was closed or it ended.",
      answers = {"Start a new leader", "Stop the swarm"},
      ask = {kind = "leader"}}, now)
  elseif m.role == "verifier" then
    for _, t in ipairs(s.tasks) do
      if t.state == "checking" then
        M.to_leader(s, t, "The verifier is gone: not checked.", now)
      end
    end
    m.inbox = {}
  else
    local t = M.task(s, m.task)
    m.inbox = {}
    if t and (t.state == "working" or t.state == "checking") then
      t.state, t.done = "lost", nil
      M.post(s, {from = "swarm", to = {"leader"}, kind = "lost",
        task = t.name, text = "The worker " .. m.name .. " is gone before "
          .. "its task was passed."}, now)
    end
  end
end

-- what was on its way to it goes back to the head of its mail
function M.requeue(m)
  local flight = m.flight
  m.flight = nil
  if flight and flight.items then
    for i = #flight.items, 1, -1 do
      table.insert(m.inbox, 1, flight.items[i])
    end
  end
end

-- the server was restarted and the agent resumed: it counts its turns from
-- none, and what waited for it in the server is dropped
function M.restarted(s, m)
  local first = m.flight and m.flight.kind == "first"
  M.requeue(m)
  m.turn, m.state, m.failed = 0, nil, nil
  if first and s.status == "running" then
    M.say(s, m.name, "The terminal server restarted while you worked. Go on "
      .. "with what you were given first, and speak as you were told to.")
  end
end

function M.stop(s, close)
  s.status = "stopped"
  for _, m in ipairs(s.members) do
    m.inbox = {}
    if close and here(m) then m.close = true end
  end
  for _, q in ipairs(board.open_questions(s)) do q.answered = "stopped" end
end

-- -------------------------------------------------------------- next --

-- in this order: the leader, the verifier, the workers
local function in_turn(s)
  local rank = {leader = 1, verifier = 2, worker = 3}
  local out = {}
  for i, m in ipairs(s.members) do out[i] = m end
  table.sort(out, function(a, b)
    if a.role ~= b.role then return rank[a.role] < rank[b.role] end
    return a.name < b.name
  end)
  return out
end

-- which of its mail may be given now: at the end of the budget the person's
-- words and the swarm's, and the results to the leader, and no more
local function sendable(s, m, spent)
  if not spent then return #m.inbox > 0 end
  for _, item in ipairs(m.inbox) do
    local post = type(item) == "number" and board.find(s, item)
    if not post or post.from == "you" or post.from == "swarm"
      or m.role == "leader" and post.kind ~= nil then
      return true
    end
  end
  return false
end

local function ready(s, t)
  for _, name in ipairs(t.after or {}) do
    local other = M.task(s, name)
    if not other or other.state ~= "passed" then return false end
  end
  return true
end

-- the one thing to do now, or nil: {kind = "notice", notice},
-- {kind = "close", member}, {kind = "send", member},
-- {kind = "start", member} or {kind = "start", task}
function M.next(s, cfg, now)
  if s.notices[1] then return {kind = "notice", notice = s.notices[1]} end
  for _, m in ipairs(s.members) do
    if m.close and m.status == "here" then
      return {kind = "close", member = m}
    end
  end
  if s.status ~= "running" then return nil end
  local spent = M.spent(s, cfg, now)
  local held = s.hold and now < s.hold
  local members = in_turn(s)
  for _, m in ipairs(members) do
    if not M.busy(m) and M.turn_free(s, cfg, m) then
      if m.status == "here" and now >= (m.hold or 0)
        and sendable(s, m, spent) then
        return {kind = "send", member = m}
      end
      local needed = m.role == "leader" or (#m.inbox > 0 and not spent)
      if m.status == "wanted" and m.role ~= "worker" and needed
        and not held then
        return {kind = "start", member = m}
      end
    end
  end
  if spent or held then return nil end
  -- another worker would meet the same error
  for _, m in ipairs(s.members) do
    if m.failed and alike(m, s.who.worker) then return nil end
  end
  local at_work = 0
  for _, t in ipairs(s.tasks) do
    if t.state == "working" then at_work = at_work + 1 end
  end
  for _, t in ipairs(s.tasks) do
    if t.state == "queued" and ready(s, t)
      and M.turn_free(s, cfg, s.who.worker)
      and (cfg.one_by_one or at_work < cfg.workers) then
      return {kind = "start", task = t}
    end
  end
end

-- what it has been given now: a verifier owes a verdict on each check, and a
-- worker with new words may be reminded anew
local function given(s, m, items)
  for _, item in ipairs(items) do
    local post = type(item) == "number" and board.find(s, item)
    if post then
      if m.role ~= "leader" then m.reminded = nil end
      if m.role == "verifier" and post.kind == "done" then
        local t = M.task(s, post.task)
        if t then t.seen = true end
      end
    end
  end
end

-- marks in the state that `action` is being done, before it is: whatever
-- happens meanwhile sees it done. Returns the member of it
function M.take(s, action, now)
  local m = action.member
  if action.kind == "notice" then
    table.remove(s.notices, 1)
  elseif action.kind == "close" then
    m.close, m.status, m.state, m.flight = nil, "closed", nil, nil
  elseif action.kind == "start" then
    local t = action.task
    if t then
      m = M.join(s, t.name, "worker")
      m.task, m.since, t.state = t.name, now, "working"
      for _, id in ipairs(t.mail or {}) do m.inbox[#m.inbox + 1] = id end
      t.mail = nil
    end
    m.status, m.since = "starting", now
    m.flight = {kind = "first", items = m.inbox, turn = 0}
    m.inbox = {}
    given(s, m, m.flight.items)
    s.used.starts = s.used.starts + 1
    s.used.turns = s.used.turns + 1
  else
    m.flight = {kind = "send", items = m.inbox, turn = m.turn}
    m.inbox = {}
    given(s, m, m.flight.items)
    m.asked = nil
    s.used.turns = s.used.turns + 1
  end
  return m
end

-- it is known to be in `pane`
function M.arrived(s, cfg, m, pane, now)
  m.status, m.pane = "here", pane
  if m.over then
    m.over = nil
    M.ended(s, cfg, m, now)
  end
end

-- it was started: `made` is what `agent.start` answered
function M.started(s, cfg, m, made, now)
  if m.status ~= "starting" then return end
  local t = m.task and M.task(s, m.task)
  if t and made.worktree then
    t.worktree, t.branch = made.worktree.path, made.worktree.branch
  end
  M.arrived(s, cfg, m, made.pane, now)
end

-- `agent.start` failed with `why`
function M.start_failed(s, m, why, now)
  s.used.starts = s.used.starts - 1
  s.used.turns = s.used.turns - 1
  local first = m.flight
  m.flight = nil
  for _, item in ipairs(first and first.items or {}) do
    m.inbox[#m.inbox + 1] = item
  end
  local t = m.task and M.task(s, m.task)
  local code = why:match("([%a_]+): ") or ""
  if code == "branch_exists" or code == "folder_exists" then
    t.try = (t.try or 1) + 1
    if t.try <= 9 then
      t.state, m.status, t.mail = "queued", "wanted", m.inbox
      return
    end
  end
  if code == "too_many" or code == "too_fast" then
    -- termi's own limits: those at work end, and then there is room
    if not s.hold or s.hold <= now then
      board.notice(s, "An agent of the swarm waits to be started", why)
    end
    s.hold = now + M.RETRY
    m.status = "wanted"
    if t then t.state, t.mail = "queued", m.inbox end
    return
  end
  m.status = "gone"
  board.notice(s, m.name .. " could not be started", why, true)
  if m.role == "leader" then
    M.stop(s, false)
  elseif t then
    t.state = "lost"
    M.post(s, {from = "swarm", to = {"leader"}, kind = "lost", task = t.name,
      text = "No worker could be started for it: " .. why}, now)
  else
    for _, x in ipairs(s.tasks) do
      if x.state == "checking" then
        M.to_leader(s, x, "No verifier could be started: not checked.", now)
      end
    end
  end
end

function M.send_failed(s, m, now)
  if not m.flight then return end
  M.requeue(m)
  s.used.turns = s.used.turns - 1
  m.hold = now + 15
  -- two minutes of refusals: what is in the pane takes no words, as the plain
  -- shell that stands where a resume failed
  m.refused = (m.refused or 0) + 1
  if m.refused >= 8 then M.gone(s, m, now) end
end

return M
