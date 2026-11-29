-- Rex config, shared by the Mac and zorya. Deployed to ~/.config/rex/init.lua.
--
-- The same file has to load on a headless Linux server and on the Mac, so the
-- platform is asked of the machine rather than assumed, and a host without a
-- browser gets an action that says so instead of one that fails.
--
-- Ladybird's headless terminal mode draws pages with Kitty graphics, so a pane
-- is just a terminal running it. Inside the pane: ctrl-l url, ctrl-r reload,
-- alt-left/right history, ctrl-q quit.

local TERMINAL = "com.superlogical.terminal"

-- The server inherits no login shell environment: on zorya systemd starts it,
-- where OSTYPE is unset completely. Ask uname instead.
local function uname()
  local r = rex.exec({ "uname", "-s" })
  if r and r.ok then return (r.stdout or ""):gsub("%s+$", "") end
  return "unknown"
end

local HOST_OS = uname()
local IS_MAC = HOST_OS == "Darwin"

-- Ladybird is an app bundle on the Mac and a plain binary on Linux.
local function find_ladybird()
  local home = os.getenv("HOME") or ""
  for _, path in ipairs({
    home .. "/Applications/Ladybird.app/Contents/MacOS/Hub",
    "/Applications/Ladybird.app/Contents/MacOS/Hub",
  }) do
    local r = rex.exec({ "test", "-x", path })
    if r and r.ok then return path end
  end
  local r = rex.exec({ "sh", "-c", "command -v ladybird" })
  local path = r and r.ok and (r.stdout or ""):gsub("%s+$", "") or ""
  if path ~= "" then return path end
  return nil
end

local LADYBIRD = find_ladybird()

local BOOKMARKS = {
  { id = "https://ladybird.org", title = "Ladybird" },
  { id = "https://www.superlogical.com/rex/docs/", title = "Rex docs" },
  { id = "https://news.ycombinator.com", title = "Hacker News" },
  { id = "https://wpt.fyi", title = "Web Platform Tests" },
}

-- Dev servers that programs in this session's terminals are listening on.
local function dev_servers()
  local items, seen = {}, {}
  local list = rex.session.list_blocks{}
  for _, b in ipairs(list and list.blocks or {}) do
    if b.creator_name == TERMINAL then
      local r = rex.block.call(TERMINAL, "ports", { block_id = b.block_id })
      local procs = {}
      for _, p in ipairs(r and r.processes or {}) do procs[p.pid] = p end
      for _, p in ipairs(r and r.ports or {}) do
        if not seen[p.port] then
          seen[p.port] = true
          local proc = procs[p.pid] or {}
          table.insert(items, {
            id = "http://localhost:" .. p.port,
            title = "localhost:" .. p.port,
            subtitle = (proc.cwd or ""):gsub("^" .. (os.getenv("HOME") or ""), "~"),
            detail = proc.script and proc.script:match("[^/]+$") or proc.name,
            icon = "server",
          })
        end
      end
    end
  end
  return items
end

-- "3000" -> localhost, "example.com" -> https, anything with a scheme as is.
local function to_url(text)
  text = text:gsub("^%s+", ""):gsub("%s+$", "")
  if text:match("^%d+$") then return "http://localhost:" .. text end
  if text:match("^localhost") or text:match("^127%.") then return "http://" .. text end
  if text:match("^%a[%w+.-]*:") then return text end
  if text:match("%.") and not text:match("%s") then return "https://" .. text end
  return "https://duckduckgo.com/?q=" .. text:gsub("[^%w%-_.~]", function(c)
    return string.format("%%%02X", c:byte())
  end)
end

rex.action{
  name = "ladybird",
  title = "Open Ladybird Pane",
  category = "Browser",
  keywords = "browser web preview ladybird",
  args = { url = "string?" },
  run = function(ctx, args)
    if not LADYBIRD then
      return { opened = false, reason = "ladybird is not installed on this host (" .. HOST_OS .. ")" }
    end

    local url = args and args.url
    if not url or url == "" then
      local items = dev_servers()
      for _, b in ipairs(BOOKMARKS) do
        table.insert(items, { id = b.id, title = b.title, subtitle = b.id, icon = "globe" })
      end
      local choice, why = rex.ui.pick{
        title = "Open in Ladybird",
        placeholder = "Pick, or type a URL, port, or search",
        items = items,
        allow_other = true,
        confirm = "Open",
      }
      if choice == nil then
        if why ~= "cancelled" then rex.log("warn", "ladybird: " .. tostring(why)) end
        return { opened = false, reason = why }
      end
      url = type(choice) == "table" and to_url(choice.text) or choice
    end

    local res, err = rex.session.new_split{
      anchor_id = ctx.block_id,
      direction = "horizontal",
      side = "after",
      ratio = 0.5,
      layout = rex.layout.block{
        flavor = "com.superlogical.terminal.shell",
        label = "ladybird",
        options = { command = { LADYBIRD, "--headless=terminal", "--profile", "rex", url }, shell = "none" },
      },
    }
    if not res then rex.log("error", "ladybird pane: " .. tostring(err)) end
    return res
  end,
}

-- No browser on this host means no binding to aim at it: on zorya the action
-- stays available for `rex do ladybird`, which reports why it cannot run.
if LADYBIRD then
  rex.bind(IS_MAC and "shift+cmd+l" or "ctrl+shift+l", "ladybird")
end
