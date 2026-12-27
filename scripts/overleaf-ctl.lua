-- CLI wrapper to control a running overleaf.nvim session over Neovim RPC.
-- Usage: nvim --clean -l scripts/overleaf-ctl.lua [options] <command> [args...]
--
-- Options:
--   --server <addr>       Explicit Neovim RPC socket address
--   --project <name>      Select session by Overleaf project name
--   --dir <path>          Select session whose sync_dir contains <path>
--   --session-dir <path>  Override session directory (default: $TMPDIR/overleaf-nvim-<uid>)
--   --timeout <sec>       Operation timeout in seconds
--
-- Commands:
--   sessions              List live overleaf.nvim sessions
--   status                Show project, mode, PDF/log paths, and sync status
--   sync-status           Show mirror disk_only, missing_on_disk, and held files
--   tree                  List project entries in display order
--   compile               Drain edits, compile on Overleaf, wait for PDF/log
--   main [path]           Get or set the project's main .tex document
--   delete <path>         Delete a project doc, file, or folder by path
--   rename <path> <name>  Rename a project entry to basename <name>

local function out_json(tbl)
  io.stdout:write(vim.json.encode(tbl) .. '\n')
end

local function fail(message, code)
  out_json({ ok = false, error = message })
  vim.cmd('cquit ' .. tostring(code or 1))
end

local function default_session_dir()
  local env_dir = os.getenv('OVERLEAF_SESSION_DIR')
  if env_dir and env_dir ~= '' then return env_dir:gsub('/+$', '') end
  local tmp = os.getenv('TMPDIR')
  if not tmp or tmp == '' then tmp = '/tmp' end
  tmp = tmp:gsub('/+$', '')
  local uid = vim.uv.getuid and vim.uv.getuid() or 'user'
  return tmp .. '/overleaf-nvim-' .. tostring(uid)
end

local function is_private_owned_file(path)
  local stat = vim.uv.fs_stat(path or '')
  if not stat or stat.type ~= 'file' then return false end
  if vim.uv.getuid and stat.uid ~= vim.uv.getuid() then return false end
  if bit.band(stat.mode, tonumber('022', 8)) ~= 0 then return false end
  return true
end

local function try_connect(server)
  if type(server) ~= 'string' or server == '' then return nil end
  local ok, chan = pcall(vim.fn.sockconnect, 'pipe', server, { rpc = true })
  if not ok or chan <= 0 then return nil end
  return chan
end

local function discover_sessions(session_dir)
  local sessions = {}
  local scan = vim.uv.fs_scandir(session_dir)
  if not scan then return sessions end
  while true do
    local name, kind = vim.uv.fs_scandir_next(scan)
    if not name then break end
    if (kind == 'file' or kind == nil) and name:match('^session%-%d+%.json$') then
      local full = session_dir .. '/' .. name
      if is_private_owned_file(full) then
        local f = io.open(full, 'r')
        if f then
          local raw = f:read('*a')
          f:close()
          local ok, data = pcall(vim.json.decode, raw)
          if ok and type(data) == 'table' and type(data.server) == 'string' then
            local chan = try_connect(data.server)
            if chan then
              vim.fn.chanclose(chan)
              data.session_file = full
              table.insert(sessions, data)
            end
          end
        end
      end
    end
  end
  table.sort(sessions, function(a, b) return (a.project_name or '') < (b.project_name or '') end)
  return sessions
end

local function path_within(child, parent)
  if type(child) ~= 'string' or type(parent) ~= 'string' or parent == '' then return false end
  local c = vim.fn.fnamemodify(child, ':p'):gsub('/+$', '')
  local p = vim.fn.fnamemodify(parent, ':p'):gsub('/+$', '')
  return c == p or c:sub(1, #p + 1) == p .. '/'
end

local function select_server(opts)
  if opts.server then return opts.server end
  local sessions = discover_sessions(opts.session_dir)
  if #sessions == 0 then
    fail('No active overleaf.nvim sessions found in ' .. opts.session_dir .. ' (connect in Neovim first)')
  end

  if opts.project then
    for _, s in ipairs(sessions) do
      if s.project_name == opts.project or s.project_id == opts.project then return s.server end
    end
    fail('No active session matching project: ' .. opts.project)
  end

  local target_dir = opts.dir or vim.fn.getcwd()
  if target_dir then
    for _, s in ipairs(sessions) do
      if s.sync_dir and path_within(target_dir, s.sync_dir) then return s.server end
    end
  end

  if #sessions == 1 and not opts.dir then return sessions[1].server end

  local names = {}
  for _, s in ipairs(sessions) do
    table.insert(names, (s.project_name or 'unknown') .. ' (' .. (s.sync_dir or s.server) .. ')')
  end
  fail('Multiple active sessions found; pass --project or --dir. Active: ' .. table.concat(names, ', '))
end

local function parse_args(argv)
  local opts = { session_dir = default_session_dir() }
  local pos = {}
  local i = 1
  while i <= #argv do
    local a = argv[i]
    if a == '--server' then
      opts.server = argv[i + 1]
      i = i + 2
    elseif a == '--project' then
      opts.project = argv[i + 1]
      i = i + 2
    elseif a == '--dir' then
      opts.dir = argv[i + 1]
      i = i + 2
    elseif a == '--session-dir' then
      opts.session_dir = (argv[i + 1] or ''):gsub('/+$', '')
      i = i + 2
    elseif a == '--timeout' then
      local sec = tonumber(argv[i + 1])
      if not sec or sec <= 0 then fail('--timeout must be a positive number of seconds') end
      opts.timeout_ms = math.floor(sec * 1000)
      i = i + 2
    elseif a == '-h' or a == '--help' then
      opts.help = true
      i = i + 1
    else
      table.insert(pos, a)
      i = i + 1
    end
  end
  return opts, pos
end

local opts, pos = parse_args(_G.arg or {})
local cmd = pos[1]

if opts.help or not cmd then
  out_json({
    ok = true,
    usage = 'nvim --clean -l scripts/overleaf-ctl.lua [--project NAME|--dir PATH|--server ADDR|--timeout SEC] <command> [args]',
    commands = { 'sessions', 'status', 'sync-status', 'tree', 'compile', 'main [path]', 'delete <path>', 'rename <path> <name>' },
  })
  vim.cmd('qall!')
end

if cmd == 'sessions' then
  out_json({ ok = true, session_dir = opts.session_dir, sessions = discover_sessions(opts.session_dir) })
  vim.cmd('qall!')
end

local rpc_args = { timeout_ms = opts.timeout_ms }
if cmd == 'main' then
  rpc_args.path = pos[2]
elseif cmd == 'delete' then
  if not pos[2] then fail('Usage: delete <project-path>') end
  rpc_args.path = pos[2]
elseif cmd == 'rename' then
  if not pos[2] or not pos[3] then fail('Usage: rename <project-path> <new-name>') end
  rpc_args.path = pos[2]
  rpc_args.new_name = pos[3]
elseif cmd ~= 'status' and cmd ~= 'sync-status' and cmd ~= 'tree' and cmd ~= 'compile' then
  fail('Unknown command: ' .. cmd)
end

local server = select_server(opts)
local chan = try_connect(server)
if not chan then fail('Neovim server is unavailable: ' .. server) end

local ok, res = pcall(
  vim.rpcrequest,
  chan,
  'nvim_exec_lua',
  'return require("overleaf.ctl").dispatch(...)',
  { cmd, rpc_args }
)
vim.fn.chanclose(chan)

if not ok then fail('RPC call failed: ' .. tostring(res)) end
if type(res) ~= 'table' then fail('Unexpected RPC response: ' .. tostring(res)) end

out_json(res)
if res.ok == false then vim.cmd('cquit 1') end
vim.cmd('qall!')
