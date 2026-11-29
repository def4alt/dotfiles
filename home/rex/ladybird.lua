-- Open every dev server that a remote Rex server starts in a Ladybird pane on
-- this Mac's Rex server (see init.lua for the pane itself).
--
--   rex -S zorya do -s SESSION ~/.config/rex/ladybird.lua [host=zorya] [rex=PATH] [panel=false]
--
-- The script runs on this Mac, so panes land on the local server. It watches the
-- remote server's terminals for new listening ports, forwards each one to a
-- local port (`rex forward`, or `ssh -L` for servers older than API revision 15,
-- which also lack the `ports` method and are polled with `ss`), then opens
-- http://localhost:PORT in a pane. `panel=false` opens the Ladybird app instead.

local TERMINAL = "com.superlogical.terminal"
local REX = rex.args.rex or "rex"
local HOST = rex.args.host or "zorya"
local APP = os.getenv("HOME") .. "/Applications/Ladybird.app"
local HUB = APP .. "/Contents/MacOS/Hub"
local PANEL = rex.args.panel ~= false
local OPEN = rex.args.open ~= false

local function open_url(url)
  if not OPEN then return end
  local port = url:match(":(%d+)")
  for _ = 1, 20 do -- the tunnel needs a moment to authenticate
    local nc = port and rex.exec({ "nc", "-z", "127.0.0.1", port }, { timeout = 2 })
    if not port or (nc and nc.ok) then break end
    rex.sleep(0.5)
  end
  local argv = PANEL
    and { REX, "run", "--split=right", "--focus=false", "--shell=none", "--",
          HUB, "--headless=terminal", "--profile", "rex", url }
    or { "open", "-a", APP, url }
  local r, err = rex.exec(argv, { env = { REX_BLOCK = false, REX_SESSION = false, REX_SERVER = false } })
  if not r or not r.ok then
    rex.log("error", "open " .. url .. ": " .. tostring(err or (r and r.stderr)))
  end
end
local IGNORE = { rex = true, tailscaled = true, sshd = true, systemd = true, ["systemd-resolve"] = true }

local modern = false -- true once the server answers `ports`, so it also has tunnels
local forwards = {} -- port -> handle
local known = nil -- port -> true; nil until the first scan (existing ports stay quiet)

-- Returns a set of { [port] = name }.
local function listening()
  local found = {}
  local lb = rex.session.list_blocks{}
  local answered = false
  for _, b in ipairs(lb and lb.blocks or {}) do
    if b.creator_name == TERMINAL then
      local r = rex.block.call(TERMINAL, "ports", { block_id = b.block_id })
      if r and r.ports then
        answered = true
        for _, p in ipairs(r.ports) do
          local a = p.address
          if a == "127.0.0.1" or a == "::1" or a == "0.0.0.0" or a == "::" then
            found[p.port] = "terminal"
          end
        end
      end
    end
  end
  modern = answered
  if answered then return found end
  local ss = rex.exec({ "ssh", HOST, "ss -ltnHp" }, { timeout = 10 })
  if not ss or not ss.ok then return found end
  for line in ss.stdout:gmatch("[^\n]+") do
    local port = line:match("%S+%s+%S+%s+%S+%s+%S-:(%d+)%s")
    local name = line:match('users:%(%("([^"]+)"')
    if port and name and not IGNORE[name] then found[tonumber(port)] = name end
  end
  return found
end

-- Old servers can't tunnel: use ssh -L on the same local port, then open it.
local function forward_ssh(port)
  local h, err = rex.exec.start({ "ssh", "-N", "-o", "ControlPath=none", "-o", "ExitOnForwardFailure=yes",
    "-L", string.format("127.0.0.1:%d:127.0.0.1:%d", port, port), HOST }, { detach = true })
  if not h then rex.log("error", "ssh -L " .. port .. " failed: " .. tostring(err)) return end
  forwards[port] = h
  rex.after(0.5, function()
    if h:running() then
      open_url("http://localhost:" .. port)
    else
      rex.log("error", "ssh -L " .. port .. " exited; is local port " .. port .. " taken?")
      forwards[port] = nil
    end
  end)
end

local function forward(port)
  if not modern then return forward_ssh(port) end
  local opened = false
  local h, err = rex.exec.start({ REX, "-S", HOST, "forward", "open", "--no-open", tostring(port) },
    { detach = true,
      stdout = function(out)
        local url = out:match("https?://%S+")
        if url and not opened then opened = true open_url(url) end
      end,
      stderr = function(e) rex.log("warn", "forward " .. port .. ": " .. e:gsub("%s+$", "")) end })
  if not h then rex.log("error", "forward " .. port .. " failed: " .. tostring(err)) return end
  forwards[port] = h
end

local function scan()
  local now = listening()
  if known == nil then known = now return end
  for port, name in pairs(now) do
    if not known[port] and not forwards[port] then
      rex.log("new port " .. port .. " (" .. name .. ")")
      forward(port)
    end
  end
  for port, h in pairs(forwards) do
    if not now[port] then
      h:kill()
      forwards[port] = nil
      rex.log("closed port " .. port)
    end
  end
  known = now
end

scan()
rex.log("watching " .. HOST .. " for new ports")
rex.on("terminal.process_changed", function() rex.after(1.5, scan) end)
rex.every(5, scan) -- safety net, and keeps the script alive
