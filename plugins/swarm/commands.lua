-- What an agent says with `termi plugin tell swarm …`. All of it is the words
-- of an agent: data, checked before anything is made of it, and answered in
-- words the agent can act on. Who speaks is the member of its pane, never
-- what it says. Pure: no `host`.
local board = require("board")
local rules = require("rules")

local M = {}

M.MAX_TASKS = 30
M.MAX_WORDS = 6000 -- of one task, in bytes

-- names that are not a task's
local RESERVED = {leader = true, verifier = true, you = true, swarm = true,
  all = true}

local FORMS = {
  tasks = [[{"tasks":[{"name":"readers","title":"Move the readers",]]
    .. [["words":"In lib/store/ …"}]}]],
  done = [[{"done":"What you did and how you checked it"}]],
  pass = [[{"pass":"readers"}]],
  back = [[{"back":"readers","text":"What must change"}]],
  to = [[{"to":["leader"],"text":"store.dart needs schema.dart too"}]],
  read = [[{"read":4}]],
}

local ROLE = {
  leader = {"tasks", "pass", "back", "to", "read"},
  worker = {"done", "to", "read"},
  verifier = {"pass", "back", "to", "read"},
}

function M.form(kind)
  return "termi plugin tell swarm '" .. FORMS[kind] .. "'"
end

local function no(why, kind)
  return "Not taken: " .. why .. (kind and ". For example: " .. M.form(kind)
    or ".")
end

local function text_of(value, max)
  if type(value) ~= "string" then return nil end
  local text = board.clean(value, max)
  return text ~= "" and text or nil
end

-- the names a post may be written to
function M.names(s)
  local names, seen = {"you"}, {you = true}
  local function put(name)
    if not seen[name] then
      names[#names + 1], seen[name] = name, true
    end
  end
  put("leader")
  if s.who.verifier then put("verifier") end
  for _, m in ipairs(s.members) do put(m.name) end
  for _, t in ipairs(s.tasks) do put(t.name) end
  return names, seen
end

-- ------------------------------------------------------------- the tasks --

local function one_task(s, given, known, i)
  local at = "task " .. i
  if type(given) ~= "table" then return nil, at .. " is no object" end
  local name = given.name
  if type(name) ~= "string" or #name > 24
    or not name:match("^[a-z][a-z0-9-]*$") or RESERVED[name] then
    return nil, at .. ": name is 1 to 24 of a-z, 0-9 and -, beginning with a "
      .. "letter, and not leader, verifier or you"
  end
  if known[name] then return nil, at .. ": there is a task " .. name end
  local title, words = text_of(given.title, 80), given.words
  if not title then return nil, at .. " has no title" end
  if type(words) ~= "string" or board.clean(words, M.MAX_WORDS + 1) == "" then
    return nil, at .. " has no words"
  end
  if #words > M.MAX_WORDS then
    return nil, at .. ": words are more than " .. M.MAX_WORDS .. " bytes; "
      .. "put the long part in a file and name it"
  end
  local after = given.after or {}
  if type(after) ~= "table" then
    return nil, at .. ": after is a list of names"
  end
  local waits = {}
  for _, other in ipairs(after) do
    if type(other) ~= "string" or not known[other] then
      return nil, at .. ": after names a task given before this one"
    end
    waits[#waits + 1] = other
  end
  known[name] = true
  return {name = name, title = (title:gsub("\n", " ")),
    words = board.clean(words, M.MAX_WORDS), after = waits,
    state = "queued"}
end

local function tasks(s, cfg, m, data, now)
  local list = data.tasks
  if type(list) ~= "table" or not list[1] then
    return no("tasks is a list of at least one", "tasks")
  end
  if #s.tasks + #list > M.MAX_TASKS then
    return no("a swarm has at most " .. M.MAX_TASKS .. " tasks")
  end
  local known, new = {}, {}
  for _, t in ipairs(s.tasks) do known[t.name] = true end
  for i, given in ipairs(list) do
    local t, why = one_task(s, given, known, i)
    if not t then return no(why, "tasks") end
    new[i] = t
  end
  local names, lines = {}, {}
  for i, t in ipairs(new) do
    s.tasks[#s.tasks + 1] = t
    names[i] = t.name
    lines[i] = "`" .. t.name .. "`: " .. t.title
  end
  -- on the board and in the graph; the words of each go to its worker alone
  board.add(s, {from = m.name, to = names, at = now,
    text = #new .. (#new == 1 and " task. " or " tasks. ")
      .. table.concat(lines, "; ")})
  board.counted(s, m.name, {}) -- no talk between two
  local many = cfg.one_by_one and "One worker works at a time."
    or cfg.workers .. " work at once."
  return "Taken: " .. #new .. (#new == 1 and " task. " or " tasks. ") .. many
    .. " Now end your turn: the results come to you as messages."
end

-- -------------------------------------------------------------- verdicts --

local function verdict(s, cfg, m, kind, data, now)
  local name = data[kind]
  local t = type(name) == "string" and rules.task(s, name)
  if not t then
    local all = {}
    for i, x in ipairs(s.tasks) do all[i] = x.name end
    return no("there is no such task; the tasks are "
      .. (all[1] and table.concat(all, ", ") or "none yet"), kind)
  end
  local text = data.text ~= nil and text_of(data.text) or nil
  if kind == "back" and not text then
    return no("back says in text what must change", "back")
  end
  if m.role == "verifier" then
    if t.state ~= "checking" then
      return no(name .. " is not with you to be checked")
    end
    t.seen = nil
    m.reminded = nil
    if kind == "pass" then
      t.state = "ready"
      rules.post(s, {from = m.name, to = {"leader"}, kind = "pass",
        task = name, text = text or "Passed."}, now)
      return "Noted: the leader has it now. End your turn."
    end
  elseif t.state == "checking" then
    return no("the verifier has " .. name .. " now: wait for its verdict")
  elseif t.state == "working" then
    return no(name .. " is still at work: write to it with to and text", "to")
  elseif t.state == "queued" or t.state == "passed" then
    return no(name .. " has no result that waits for you")
  elseif kind == "pass" then
    t.state = "passed"
    rules.post(s, {from = m.name, to = {}, task = name,
      text = "`" .. name .. "` is passed." .. (text and " " .. text or "")},
      now)
    local worker = rules.member(s, name)
    if worker and worker.status == "here" then worker.close = true end
    local left = 0
    for _, x in ipairs(s.tasks) do
      if x.state ~= "passed" then left = left + 1 end
    end
    if left > 0 then return "Passed. " .. left .. " left. End your turn." end
    board.notice(s, "The swarm passed all its tasks",
      #s.tasks .. " of " .. #s.tasks)
    return "Passed. That was the last one: sum up for the person."
  end
  -- it goes back
  local worker = rules.member(s, name)
  if not worker then return no(name .. " has no worker yet") end
  if worker.status == "here" then
    t.state = "working"
    worker.reminded = nil
    local _, held = rules.post(s, {from = m.name, to = {name}, kind = "back",
      task = name, text = text}, now)
    if held then
      return "Held: you two wrote " .. board.PAIR .. " posts to each other; "
        .. "the person is asked. End your turn."
    end
    return "Sent back to " .. name .. ". End your turn."
  end
  -- its worker is gone: another does it, and is told what there is
  t.words = board.clean(t.words .. "\n\nAn earlier worker did not finish "
    .. "this; its work may be on the branch " .. tostring(t.branch)
    .. ". What must change: " .. text, M.MAX_WORDS + board.MAX_TEXT)
  t.state = "queued"
  return "A new worker will be started for " .. name .. ". End your turn."
end

-- ----------------------------------------------------------------- posts --

local function post(s, m, data, now)
  local to = type(data.to) == "string" and {data.to} or data.to
  local text = text_of(data.text)
  if type(to) ~= "table" or not text then
    return no("a post has to, a list of names, and text", "to")
  end
  local names, known = M.names(s)
  local out, seen = {}, {}
  for _, name in ipairs(to) do
    if type(name) ~= "string" or not known[name] then
      return no("there is nobody called " .. board.clean(tostring(name), 30)
        .. "; there are " .. table.concat(names, ", "), "to")
    end
    if name ~= m.name and not seen[name] then
      out[#out + 1], seen[name] = name, true
    end
  end
  if data.answers ~= nil then
    local answers = {}
    for _, a in ipairs(type(data.answers) == "table" and data.answers or {}) do
      local said = text_of(a, 24)
      if said then answers[#answers + 1] = (said:gsub("\n", " ")) end
    end
    if not seen.you or #out > 1 or #answers < 1 or #answers > 4 then
      return no("a question with answers is to you alone, with 1 to 4 answers")
    end
    if #board.open_questions(s) >= board.MAX_OPEN then
      return no("too many questions wait for the person already")
    end
    local about = type(data.about) == "string" and rules.task(s, data.about)
    if not about and m.role == "worker" then about = rules.task(s, m.task) end
    local q = rules.question(s, {from = m.name, text = text,
      answers = answers, about = about and about.name or nil}, now)
    board.counted(s, m.name, {"you"})
    m.asked = true
    return "Asked as #" .. q.id .. ". End your turn: the answer comes to you "
      .. "as a message."
  end
  local sent, held = rules.post(s, {from = m.name, to = out, text = text}, now)
  if held then
    return "#" .. sent.id .. " is held: you two wrote " .. board.PAIR
      .. " posts to each other, and the person is asked whether you may go "
      .. "on. End your turn."
  end
  if seen.you then
    board.notice(s, m.name .. " writes to you", text)
  end
  if out[1] and not (#out == 1 and out[1] == "you") then m.asked = true end
  return "Posted as #" .. sent.id .. "."
end

local function read(s, data)
  local found = type(data.read) == "number" and board.find(s, data.read)
  if not found then
    return no("there is no post of that number; the board keeps the newest "
      .. board.MAX_POSTS .. ", up to #" .. s.last_post, "read")
  end
  local to = table.concat(found.to or {}, ", ")
  return "#" .. found.id .. " from " .. (found.from == "you" and "the person"
    or found.from) .. (to ~= "" and " to " .. to or "") .. ":\n  "
    .. found.text:gsub("\n", "\n  ")
end

-- takes what the member `m` says and returns what it is answered
function M.take(s, cfg, m, data, now)
  local role = ROLE[m.role]
  if type(data) ~= "table" then
    return no("that is no JSON object", role[1])
  end
  local kinds = {}
  for _, kind in ipairs{"tasks", "done", "pass", "back", "to", "read"} do
    if data[kind] ~= nil then kinds[#kinds + 1] = kind end
  end
  local kind = kinds[1]
  if #kinds ~= 1 then
    return no("one of " .. table.concat(role, ", ") .. " is to be there", "to")
  end
  local may = false
  for _, k in ipairs(role) do may = may or k == kind end
  if not may then
    return no("that is not for a " .. m.role .. "; you have "
      .. table.concat(role, ", "), role[1])
  end
  if kind == "tasks" then return tasks(s, cfg, m, data, now) end
  if kind == "pass" or kind == "back" then
    return verdict(s, cfg, m, kind, data, now)
  end
  if kind == "to" then return post(s, m, data, now) end
  if kind == "read" then return read(s, data) end
  -- done
  local t = rules.task(s, m.task)
  local said = text_of(data.done)
  if not said then return no("done says what you did", "done") end
  if not t or t.state ~= "working" then
    return "Noted. Your task is not open any more: end your turn."
  end
  t.done = said
  if not rules.busy(m) then rules.finish(s, cfg, t, now) end
  return "Taken. End your turn now."
end

return M
