#!/usr/bin/env -S nvim --clean -l
-- Control a running overleaf.nvim session over Neovim RPC. Self-contained: it
-- may be symlinked or copied anywhere, for instance onto $PATH.

local USAGE = [[
overleaf-ctl: control the Overleaf project open in a running Neovim

Usage: overleaf-ctl [options] <command> [args]

Commands (paths are project paths such as chapters/intro.tex):
  sessions              List connected Neovim sessions
  status                Project, mode, main document, last PDF/log, mirror state
  sync-status           Mirror files not in step with Overleaf, and "sending"
  tree                  List project entries
  compile               Send pending edits, compile, download PDF and log
  main [path]           Show or set the main document
  rename <path> <name>  Rename in place; <name> has no slash
  delete <path>         Delete a doc, file or empty folder
  delete -r <path>      Delete a folder and everything in it

Options (at most one of --project, --dir and --server):
  --project <name|id>   Select the session by project
  --dir <path>          Select the session whose mirror contains <path>
  --server <addr>       Select the session by Neovim RPC socket
  --timeout <sec>       Limit for the command (default 30; compile 300)
  --session-dir <path>  Where to look for sessions (or $OVERLEAF_SESSION_DIR)
  --                    End of options, for paths starting with "-"
  -h, --help            Show this text

Session: with no selection option, the mirror containing the current directory
is used, else the only session. Setting main, rename and delete never use "the
only session": run them inside the mirror or pass --project.

Output: one line of JSON with "ok" and, on failure, "error".
Exit status: 0 if ok, 1 if not, 2 for a usage error.
]]

local uv = vim.uv
local GRACE_MS = 5000

local function finish(result, code)
  io.stdout:write(vim.json.encode(result) .. '\n')
  io.stdout:flush()
  if vim.in_fast_event() then
    -- os.exit() is refused in the watchdog's callback.
    local has_ffi, ffi = pcall(require, 'ffi')
    if has_ffi then
      ffi.cdef('void _exit(int);')
      ffi.C._exit(code)
    end
    uv.kill(uv.getpid(), 'sigkill')
  end
  os.exit(code)
end

local function fail(message) finish({ ok = false, error = message }, 1) end
local function usage_error(message) finish({ ok = false, error = message .. ' (see overleaf-ctl --help)' }, 2) end

-- Same path as session_dir() in lua/overleaf/ctl.lua.
local function default_session_dir()
  local override = os.getenv('OVERLEAF_SESSION_DIR')
  if override and override ~= '' then return override end
  local state = os.getenv('XDG_STATE_HOME')
  if not state or state == '' then state = uv.os_homedir() .. '/.local/state' end
  return state .. '/overleaf-nvim'
end

-- A session file says which socket receives our commands, so nothing on the
-- way there may be under another user's control.
local function is_private(path, kind)
  local stat = uv.fs_lstat(path)
  return stat ~= nil
    and stat.type == kind
    and stat.uid == uv.getuid()
    and (kind == 'socket' or bit.band(stat.mode, tonumber('022', 8)) == 0)
end

local function connect(server)
  local ok, chan = pcall(vim.fn.sockconnect, 'pipe', server, { rpc = true })
  if ok and chan > 0 then return chan end
end

--- Why a session file is not used, or nil and its session.
local function load_session(path)
  if not is_private(path, 'file') then return 'not a file that only you can write to' end
  local file, open_err = io.open(path, 'r')
  if not file then return open_err end
  local ok, data = pcall(vim.json.decode, file:read('*a'))
  file:close()
  if not ok or type(data) ~= 'table' or type(data.server) ~= 'string' then return 'not a valid session file' end
  if not uv.fs_lstat(data.server) then return 'its Neovim has exited' end
  if not is_private(data.server, 'socket') then return 'its Neovim socket belongs to another user' end
  local chan = connect(data.server)
  if not chan then return 'its Neovim has exited' end
  vim.fn.chanclose(chan)
  return nil, data
end

---@return table sessions, string[] ignored "path: reason"
local function discover_sessions(dir)
  local sessions, ignored = {}, {}
  if not uv.fs_lstat(dir) then return sessions, ignored end
  if not is_private(dir, 'directory') then
    fail('Not using ' .. dir .. ': it must be a directory that you own and others cannot write to (chmod 700)')
  end
  for name in vim.fs.dir(dir) do
    if name:match('^session%-%d+%.json$') then
      local path = dir .. '/' .. name
      local reason, session = load_session(path)
      table.insert(reason and ignored or sessions, reason and path .. ': ' .. reason or session)
    end
  end
  table.sort(sessions, function(a, b) return tostring(a.project_name) < tostring(b.project_name) end)
  return sessions, ignored
end

local function real(path)
  local absolute = vim.fn.fnamemodify(path, ':p'):gsub('(.)/+$', '%1')
  return uv.fs_realpath(absolute) or absolute
end

local function contains(parent, child)
  return child == parent or child:sub(1, #parent + 1) == parent:gsub('/$', '') .. '/'
end

local function select_session(opts, changes_project)
  if opts.server then return { server = opts.server } end
  local sessions, ignored = discover_sessions(opts.session_dir)
  if #sessions == 0 then
    local why = #ignored > 0 and '. Ignored: ' .. table.concat(ignored, '; ') or ''
    fail(
      'No Neovim is connected to Overleaf: run :Overleaf connect in Neovim (looked in '
        .. opts.session_dir
        .. ')'
        .. why
    )
  end

  local names = {}
  for _, s in ipairs(sessions) do
    table.insert(names, string.format('%s [%s]', s.project_name, s.project_id))
  end
  local active = '. Connected: ' .. table.concat(names, ', ')

  if opts.project then
    local found
    for _, s in ipairs(sessions) do
      if s.project_id == opts.project or s.project_name == opts.project then
        if found and found.project_id ~= s.project_id then
          fail('Several connected projects are named ' .. opts.project .. '; pass --project <id>' .. active)
        end
        found = found or s
      end
    end
    return found or fail('No Neovim is connected to project ' .. opts.project .. active)
  end

  local dir = real(opts.dir or uv.cwd())
  local found
  for _, s in ipairs(sessions) do
    if s.sync_dir and contains(real(s.sync_dir), dir) then
      if found and found.project_id ~= s.project_id then
        fail('Several projects share this mirror; pass --project <id>' .. active)
      end
      found = found or s
    end
  end
  if found then return found end
  if opts.dir then fail('No connected project is mirrored at ' .. opts.dir .. active) end

  -- A sibling of a mirror is most likely another project that is not connected.
  for _, s in ipairs(sessions) do
    local root = s.sync_dir and vim.fs.dirname(real(s.sync_dir))
    if root and dir ~= root and contains(root, dir) then
      fail('The project in the current directory is not connected; pass --project to use another' .. active)
    end
  end
  if #sessions > 1 then fail('Several sessions are connected; pass --project' .. active) end
  if changes_project then
    fail('Not inside a project mirror; pass --project to say which project to change' .. active)
  end
  return sessions[1]
end

local function parse_args(argv)
  local opts, pos = { session_dir = default_session_dir() }, {}
  local valued = {
    ['--server'] = 'server',
    ['--project'] = 'project',
    ['--dir'] = 'dir',
    ['--session-dir'] = 'session_dir',
    ['--timeout'] = 'timeout',
  }
  local i = 1
  while i <= #argv do
    local a = argv[i]
    if a == '--' then
      vim.list_extend(pos, argv, i + 1)
      break
    elseif valued[a] then
      i = i + 1
      if not argv[i] or argv[i] == '' then usage_error(a .. ' needs a value') end
      opts[valued[a]] = argv[i]
    elseif a == '-h' or a == '--help' then
      opts.help = true
    elseif a == '-r' then
      opts.recursive = true
    elseif a:sub(1, 1) == '-' then
      usage_error('Unknown option ' .. a)
    else
      table.insert(pos, a)
    end
    i = i + 1
  end
  if (opts.server and 1 or 0) + (opts.project and 1 or 0) + (opts.dir and 1 or 0) > 1 then
    usage_error('Pass only one of --project, --dir and --server')
  end
  opts.session_dir = opts.session_dir:gsub('(.)/+$', '%1')
  if opts.timeout then
    local seconds = tonumber(opts.timeout)
    if not seconds or not (seconds > 0 and seconds <= 86400) then
      usage_error('--timeout needs a number of seconds, at most 86400')
    end
    opts.timeout_ms = math.ceil(seconds * 1000)
  end
  return opts, pos
end

-- command -> { fewest arguments, most arguments, synopsis }
local COMMANDS = {
  sessions = { 0, 0, '(no arguments)' },
  status = { 0, 0, '(no arguments)' },
  ['sync-status'] = { 0, 0, '(no arguments)' },
  tree = { 0, 0, '(no arguments)' },
  compile = { 0, 0, '(no arguments)' },
  main = { 0, 1, '[path]' },
  rename = { 2, 2, '<path> <name>' },
  delete = { 1, 1, '[-r] <path>' },
}

local function main()
  local opts, pos = parse_args(_G.arg)
  local cmd = table.remove(pos, 1)
  if opts.help then
    io.stdout:write(USAGE)
    os.exit(0)
  end
  if not cmd then usage_error('No command given') end
  if not COMMANDS[cmd] then usage_error('Unknown command ' .. cmd) end
  if #pos < COMMANDS[cmd][1] or #pos > COMMANDS[cmd][2] then
    usage_error('Usage: overleaf-ctl ' .. cmd .. ' ' .. COMMANDS[cmd][3])
  end
  if opts.recursive and cmd ~= 'delete' then usage_error('-r only applies to delete') end

  -- Neovim answers no RPC while it waits at some prompts, and rpcrequest() has no
  -- timeout of its own.
  local timeout_ms = opts.timeout_ms or (cmd == 'compile' and 300000 or 30000)
  uv.new_timer():start(
    timeout_ms + GRACE_MS,
    0,
    function() fail('Neovim did not respond; it may be stopped, busy or waiting for a key press') end
  )

  if cmd == 'sessions' then
    local sessions, ignored = discover_sessions(opts.session_dir)
    finish({ ok = true, sessions = sessions, ignored = ignored }, 0)
  end

  local session = select_session(opts, cmd == 'rename' or cmd == 'delete' or (cmd == 'main' and #pos > 0))
  local chan = connect(session.server)
  if not chan then
    fail('No Neovim listens on ' .. session.server .. '; run "overleaf-ctl sessions" to list the sessions')
  end

  local function call(fn, ...)
    local code = 'return require("overleaf.ctl").' .. fn .. '(...)'
    local ok, result = pcall(vim.rpcrequest, chan, 'nvim_exec_lua', code, { ... })
    if not ok then
      local message = tostring(result)
      if message:find("module 'overleaf.ctl' not found", 1, true) then
        fail('That Neovim has no overleaf.nvim with overleaf-ctl support; update the plugin and restart Neovim')
      elseif message:find('closed by the peer', 1, true) or message:find('Invalid channel', 1, true) then
        fail('Neovim exited or closed the connection during "' .. cmd .. '"; check whether it took effect')
      end
      fail('Neovim reported an error: ' .. message:gsub('\n.*', ''))
    end
    return result
  end

  -- Polling keeps the editor responsive: a call that waited for the result there
  -- would block typing until the compile is done.
  local job = call('start', cmd, {
    path = pos[1],
    new_name = pos[2],
    recursive = opts.recursive,
    timeout_ms = timeout_ms,
    project_id = session.project_id,
  })
  while true do
    local answer = call('poll', job)
    if answer.done then finish(answer.result, answer.result.ok and 0 or 1) end
    vim.wait(50)
  end
end

-- Even a bug here must reach the caller as JSON.
local ok, err = xpcall(main, debug.traceback)
if not ok then fail('Internal error in overleaf-ctl: ' .. tostring(err)) end
