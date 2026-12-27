-- The board: what the members of a swarm and the person write to each other,
-- and the notices the person is shown. Pure: no `host`.
local M = {}

M.MAX_POSTS = 200
M.MAX_BYTES = 128 * 1024 -- of all the texts on the board
M.MAX_TEXT = 4000 -- of one post, in bytes
M.MAX_OPEN = 8 -- questions that wait for the person
M.PAIR = 6 -- posts two members may write only to each other

-- what may be typed into an agent and shown on the board: no control
-- character but line breaks and tabs, no mark that turns the text around,
-- and at most `max` bytes, cut between two characters
function M.clean(text, max)
  text = tostring(text):gsub("\r\n", "\n")
  text = text:gsub("[%z\1-\8\11-\31\127]", "")
  text = text:gsub("\194[\128-\159]", ""):gsub("\216\156", "")
  text = text:gsub("\226\128[\142\143\170-\174]", "")
  text = text:gsub("\226\129[\166-\169]", "")
  if #text > (max or M.MAX_TEXT) then
    local n = (max or M.MAX_TEXT) - 3
    while n > 0 and (text:byte(n + 1) or 0) >= 128
      and text:byte(n + 1) < 192 do
      n = n - 1
    end
    text = text:sub(1, n) .. "…"
  end
  return (text:gsub("^%s+", ""):gsub("%s+$", ""))
end

function M.find(s, id)
  for _, post in ipairs(s.posts) do
    if post.id == id then return post end
  end
end

function M.open_questions(s)
  local open = {}
  for _, post in ipairs(s.posts) do
    if post.ask and not post.answered then open[#open + 1] = post end
  end
  return open
end

-- a post gets the next number. When the board is full the oldest go, but for
-- questions that wait for the person
function M.add(s, post)
  s.last_post = s.last_post + 1
  post.id = s.last_post
  post.text = M.clean(post.text)
  s.posts[#s.posts + 1] = post
  local bytes = 0
  for _, p in ipairs(s.posts) do bytes = bytes + #p.text end
  local i = 1
  while i < #s.posts and (#s.posts > M.MAX_POSTS or bytes > M.MAX_BYTES) do
    local old = s.posts[i]
    if old.ask and not old.answered then
      i = i + 1
    else
      bytes = bytes - #old.text
      table.remove(s.posts, i)
      s.older = true
    end
  end
  return post
end

function M.pair(a, b)
  if a > b then a, b = b, a end
  return a .. "|" .. b
end

-- counts a post of one member to others; true where it is one more than two
-- that only answer each other may write
function M.counted(s, from, to)
  local key = #to == 1 and to[1] ~= "you" and M.pair(from, to[1]) or nil
  for other in pairs(s.pairs) do
    local a, b = other:match("^(.-)|(.*)$")
    if other ~= key and (a == from or b == from) then s.pairs[other] = nil end
  end
  if not key then return false end
  s.pairs[key] = (s.pairs[key] or 0) + 1
  return s.pairs[key] > M.PAIR
end

-- a notice for the person, shown when the effects are carried out
function M.notice(s, title, body, waits)
  local n = {title = M.clean(title, 80), body = M.clean(body or "", 300),
    waits = waits}
  s.notices[#s.notices + 1] = n
  return n
end

return M
