-- Runs scripts/overleaf-ctl.lua itself against headless Neovim sessions whose
-- bridge is mocked, so nothing reaches Overleaf.
local repo = vim.fn.getcwd()
local script = repo .. '/scripts/overleaf-ctl.lua'

local SESSION = [==[
  vim.opt.rtp:prepend(%q)
  local name, sync_dir = %q, %q
  local overleaf, bridge = require('overleaf'), require('overleaf.bridge')
  overleaf.setup({ sync_dir = sync_dir ~= '' and sync_dir or nil, cookie = 'overleaf_session2=x' })
  local state = overleaf._state
  state.connected, state.project_id, state.project_name, state.csrf_token = true, 'id-' .. name, name, 'csrf'
  require('overleaf.mode').init('owner', false, 'u')
  require('overleaf.project')._project_tree = {
    { id = 'd1', name = 'main.tex', path = 'main.tex', type = 'doc' },
    { id = 'd2', name = '-odd "]] name.tex', path = '-odd "]] name.tex', type = 'doc' },
  }
  _G.sent = {}
  bridge.request = function(method, _, cb)
    table.insert(_G.sent, method)
    vim.defer_fn(function() cb(nil, { status = 'failure' }) end, method == 'compile' and 1500 or 10)
  end
  require('overleaf.sync').start(name)
  require('overleaf.ctl').write_session(state)
]==]

describe('overleaf-ctl', function()
  local root, env, started

  before_each(function()
    -- Short, because a socket path is limited to about 100 bytes.
    root = assert(vim.uv.fs_realpath(assert(vim.uv.fs_mkdtemp('/tmp/olctl-XXXXXX'))))
    vim.fn.mkdir(root .. '/mirror', 'p')
    vim.fn.mkdir(root .. '/elsewhere', 'p')
    env = { XDG_STATE_HOME = root .. '/state', OVERLEAF_SESSION_DIR = '', TMPDIR = root }
    started = {}
  end)

  after_each(function()
    for _, s in ipairs(started) do
      vim.uv.kill(s.proc.pid, 'sigcont')
      s.proc:kill('sigkill')
      s.proc:wait()
    end
    vim.fn.delete(root, 'rf')
  end)

  local function session(name, opts)
    opts = opts or {}
    local file = root .. '/' .. name .. '.lua'
    local mirror = opts.no_mirror and '' or root .. '/mirror'
    vim.fn.writefile(vim.split(SESSION:format(repo, name, mirror), '\n'), file)
    local s = { socket = root .. '/' .. name .. '.sock' }
    s.proc = vim.system(
      { vim.v.progpath, '--clean', '--headless', '--listen', s.socket, '-c', 'luafile ' .. file },
      { env = env }
    )
    table.insert(started, s)
    s.file = root .. '/state/overleaf-nvim/session-' .. s.proc.pid .. '.json'
    assert(vim.wait(5000, function() return vim.uv.fs_stat(s.file) ~= nil end, 20), 'session did not start')
    s.chan = vim.fn.sockconnect('pipe', s.socket, { rpc = true })
    s.sent = function() return vim.rpcrequest(s.chan, 'nvim_exec_lua', 'return _G.sent', {}) end
    return s
  end

  local function spawn(args, cwd, path)
    local argv = vim.list_extend({ vim.v.progpath, '--clean', '-l', path or script }, args)
    return vim.system(argv, { cwd = cwd or root .. '/elsewhere', env = env, text = true })
  end

  local function cli(args, cwd, path)
    local out = spawn(args, cwd, path):wait(20000)
    local ok, res = pcall(vim.json.decode, out.stdout)
    return ok and res or out.stdout, out.code
  end

  it('works from any directory, as a copy, a symlink or an executable on PATH', function()
    session('Alpha', { no_mirror = true })
    vim.fn.mkdir(root .. '/bin')
    vim.uv.fs_symlink(script, root .. '/bin/overleaf-ctl')
    vim.uv.fs_copyfile(script, root .. '/copy.lua')
    for _, path in ipairs({ script, root .. '/bin/overleaf-ctl', root .. '/copy.lua' }) do
      local res, code = cli({ 'main' }, '/', path)
      assert.same({ true, 'Alpha', 0 }, { res.ok, res.project_name, code })
    end
    local out = vim
      .system({ 'sh', '-c', 'overleaf-ctl tree' }, {
        cwd = '/',
        env = vim.tbl_extend('force', env, {
          PATH = root .. '/bin:' .. vim.fs.dirname(vim.v.progpath) .. ':' .. vim.env.PATH,
        }),
      })
      :wait(20000)
    assert.equals(2, #vim.json.decode(out.stdout).entries)
  end)

  it('never changes a project that was not named or entered', function()
    local alpha = session('Alpha')
    vim.fn.mkdir(root .. '/mirror/Beta')
    for _, case in ipairs({
      { { 'delete', 'main.tex' }, root .. '/mirror/Beta', 'not connected' },
      { { 'compile' }, root .. '/mirror/Beta', 'not connected' },
      { { 'delete', 'main.tex' }, root .. '/elsewhere', '--project' },
      { { 'rename', 'main.tex', 'b.tex' }, root .. '/elsewhere', '--project' },
      { { 'main', 'main.tex' }, root .. '/elsewhere', '--project' },
      { { '--project', 'Beta', 'delete', 'main.tex' }, root .. '/mirror/Alpha', 'Beta' },
      { { '--dir', root .. '/elsewhere', 'delete', 'main.tex' }, root .. '/mirror/Alpha', 'mirrored at' },
    }) do
      local res, code = cli(case[1], case[2])
      assert.same({ false, 1 }, { res.ok, code })
      assert.is_truthy(res.error:find(case[3], 1, true), res.error)
      assert.is_truthy(res.error:find('Connected: Alpha [id-Alpha]', 1, true), res.error)
    end
    assert.same({}, alpha.sent())

    assert.equals('main.tex', cli({ '--project', 'Alpha', 'delete', 'main.tex' }).deleted)
    assert.is_true(cli({ 'delete', '--', '-odd "]] name.tex' }, root .. '/mirror/Alpha').ok)
    assert.same({ 'deleteEntity', 'deleteEntity' }, alpha.sent())
  end)

  it('rejects unknown, incomplete and surplus arguments', function()
    local alpha = session('Alpha')
    for _, args in ipairs({
      { 'delete', 'main.tex', '--projct', 'Beta' },
      { 'delete', 'main.tex', '--project' },
      { 'delete', 'main.tex', 'other.tex' },
      { 'delete' },
      { 'compile', '-r' },
      { '--server', alpha.socket, '--project', 'Beta', 'delete', 'main.tex' },
      { 'compile', '--timeout', 'nan' },
      { 'nope' },
      {},
    }) do
      local res, code = cli(args, root .. '/mirror/Alpha')
      assert.same({ false, 2 }, { res.ok, code })
    end
    assert.same({}, alpha.sent())
    local help, code = cli({ '--help' })
    assert.equals(0, code)
    assert.is_truthy(help:find('Usage: overleaf-ctl', 1, true))
  end)

  it('selects among several sessions and follows symlinks', function()
    session('Alpha')
    session('Beta')
    assert.equals(2, #cli({ 'sessions' }).sessions)
    assert.is_truthy(cli({ 'status' }).error:find('Several sessions', 1, true))
    assert.equals('Beta', cli({ 'status', '--project', 'id-Beta' }).project_name)
    vim.uv.fs_symlink(root .. '/mirror/Beta', root .. '/link')
    assert.equals('Beta', cli({ 'status', '--dir', root .. '/link' }).project_name)
  end)

  it('ignores session files another user could have changed, and dead sessions', function()
    local alpha = session('Alpha')
    local dir = root .. '/state/overleaf-nvim'
    vim.fn.writefile({ '{"server":"' .. root .. '/gone.sock","project_name":"Dead"}' }, dir .. '/session-1.json')
    vim.fn.writefile({ 'not json' }, dir .. '/session-2.json')
    vim.uv.fs_symlink(alpha.file, dir .. '/session-3.json')
    local found = cli({ 'sessions' })
    assert.equals(1, #found.sessions)
    table.sort(found.ignored)
    for i, reason in ipairs({ 'its Neovim has exited', 'not a valid session file', 'only you can write to' }) do
      assert.is_truthy(found.ignored[i]:find(reason, 1, true), found.ignored[i])
    end
    vim.uv.fs_chmod(alpha.file, tonumber('666', 8))
    local message = cli({ 'status' }).error
    assert.is_truthy(message:find('run :Overleaf connect in Neovim', 1, true), message)
    assert.is_truthy(message:find('its Neovim has exited', 1, true), message)
    vim.uv.fs_chmod(alpha.file, tonumber('600', 8))
    vim.uv.fs_chmod(dir, tonumber('777', 8))
    local res, code = cli({ 'sessions' })
    assert.equals(1, code)
    assert.is_truthy(res.error:find('others cannot write to', 1, true))
  end)

  it('asks which project is meant when two share a mirror', function()
    local alpha = session('Alpha')
    local other = vim.json.decode(table.concat(vim.fn.readfile(alpha.file)))
    other.project_id = 'id-other'
    local path = root .. '/state/overleaf-nvim/session-1.json'
    vim.fn.writefile({ vim.json.encode(other) }, path)
    vim.uv.fs_chmod(path, tonumber('600', 8))
    local res = cli({ 'delete', 'main.tex' }, root .. '/mirror/Alpha')
    assert.is_truthy(res.error:find('share this mirror', 1, true))
    -- The stale file's project is not the one open there.
    res = cli({ '--project', 'id-other', 'delete', 'main.tex' })
    assert.is_truthy(res.error:find('switched to another project', 1, true))
    assert.same({}, alpha.sent())
  end)

  it('gives up on a Neovim that does not answer', function()
    local alpha = session('Alpha')
    vim.uv.kill(alpha.proc.pid, 'sigstop')
    local res, code = cli({ '--timeout', '0.1', 'status', '--project', 'Alpha' })
    assert.equals(1, code)
    assert.is_truthy(res.error:find('did not respond', 1, true))
  end)

  it('says when Neovim exits during a command or lacks the plugin', function()
    local alpha = session('Alpha')
    local running = spawn({ 'compile' }, root .. '/mirror/Alpha')
    assert(vim.wait(5000, function() return alpha.sent()[1] == 'compile' end, 20))
    alpha.proc:kill('sigkill')
    local res = vim.json.decode(running:wait(20000).stdout)
    assert.is_truthy(res.error:find('Neovim exited or closed the connection', 1, true), res.error)

    local bare = { socket = root .. '/bare.sock' }
    bare.proc = vim.system({ vim.v.progpath, '--clean', '--headless', '--listen', bare.socket }, { env = env })
    table.insert(started, bare)
    assert(vim.wait(5000, function() return vim.uv.fs_stat(bare.socket) ~= nil end, 20))
    res = cli({ '--server', bare.socket, 'status' })
    assert.is_truthy(res.error:find('update the plugin', 1, true), res.error)
    res = cli({ '--server', root .. '/none.sock', 'status' })
    assert.is_truthy(res.error:find('No Neovim listens on', 1, true), res.error)
  end)

  it('leaves the editor responsive during a compile', function()
    local alpha = session('Alpha')
    local running = spawn({ 'compile' }, root .. '/mirror/Alpha')
    assert(vim.wait(5000, function() return alpha.sent()[1] == 'compile' end, 20))
    vim.rpcrequest(alpha.chan, 'nvim_input', 'itext<Esc>')
    local t = vim.uv.hrtime()
    local line = function() return vim.rpcrequest(alpha.chan, 'nvim_buf_get_lines', 0, 0, 1, false)[1] end
    assert(vim.wait(5000, function() return line() == 'text' end, 10))
    assert.is_true((vim.uv.hrtime() - t) / 1e6 < 700)
    assert.equals('failure', vim.json.decode(running:wait(20000).stdout).status)
  end)
end)
