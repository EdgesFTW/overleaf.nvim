local overleaf = require('overleaf')
local ctl = require('overleaf.ctl')
local config = require('overleaf.config')
local bridge = require('overleaf.bridge')
local project = require('overleaf.project')
local sync = require('overleaf.sync')
local mode = require('overleaf.mode')

-- Start a command and wait for its result, as the CLI does.
local function run(cmd, args)
  local id = ctl.start(cmd, args)
  local answer
  vim.wait(5000, function()
    answer = ctl.poll(id)
    return answer.done
  end, 5)
  return answer.result
end

describe('overleaf.ctl', function()
  local tmpdir
  local orig_request
  local orig_open_pdf

  before_each(function()
    tmpdir = vim.fn.tempname()
    vim.fn.mkdir(tmpdir, 'p', tonumber('700', 8))
    config.setup({ pdf_dir = tmpdir, sync_dir = tmpdir .. '/sync', cookie = 'overleaf_session2=test' })
    orig_request = bridge.request
    orig_open_pdf = overleaf._open_pdf

    overleaf._state.connected = true
    overleaf._state.project_id = 'proj-1'
    overleaf._state.project_name = 'Prelim'
    overleaf._state.csrf_token = 'csrf-1'
    overleaf._state.root_doc_id = 'doc-main'
    overleaf._state.pdf_path = nil
    overleaf._state.log_path = nil
    overleaf._state.build_id = nil
    overleaf._state.documents = {}
    mode.init('owner', false, 'user-1')
    project._project_tree = {
      { id = 'doc-main', name = 'thesis.tex', path = 'thesis.tex', type = 'doc', parent_id = 'root' },
      {
        id = 'doc-ch1',
        name = '1_Intro.tex',
        path = 'Subsections/1_Intro.tex',
        type = 'doc',
        parent_id = 'folder-sub',
      },
      { id = 'folder-sub', name = 'Subsections', path = 'Subsections/', type = 'folder', parent_id = 'root' },
    }
    sync.start('Prelim')
  end)

  after_each(function()
    ctl.remove_session()
    sync.stop()
    bridge.request = orig_request
    overleaf._open_pdf = orig_open_pdf
    overleaf._state.connected = false
    overleaf._state.project_id = nil
    overleaf._state.project_name = nil
    overleaf._state.root_doc_id = nil
    overleaf._state.pdf_path = nil
    overleaf._state.log_path = nil
    project._project_tree = {}
    vim.fn.delete(tmpdir, 'rf')
  end)

  it('writes and removes private session descriptor', function()
    ctl.write_session(overleaf._state)
    local path = ctl.session_file()
    if vim.v.servername ~= '' then
      local stat = vim.uv.fs_stat(path)
      assert.is_not_nil(stat)
      assert.equals(0, bit.band(stat.mode, tonumber('077', 8)))
      local f = assert(io.open(path, 'r'))
      local data = vim.json.decode(f:read('*a'))
      f:close()
      assert.equals('Prelim', data.project_name)
      assert.equals('proj-1', data.project_id)
      ctl.remove_session()
      assert.is_nil(vim.uv.fs_stat(path))
    end
  end)

  it('parses LaTeX errors and warnings from compile log', function()
    local log = table.concat({
      '(./thesis.tex',
      '(./Subsections/1_Intro.tex',
      '! Undefined control sequence.',
      'l.42 \\badmacro',
      'LaTeX Warning: Reference `fig:missing` on page 3 undefined on input line 55.',
      ')',
      ')',
    }, '\n')
    local summary = ctl.parse_log_summary(log)
    assert.equals(1, #summary.errors)
    assert.equals('./Subsections/1_Intro.tex', summary.errors[1].file)
    assert.equals(42, summary.errors[1].line)
    assert.equals('Undefined control sequence.', summary.errors[1].message)
    assert.equals(1, #summary.warnings)
    assert.equals(55, summary.warnings[1].line)
  end)

  it('lists project tree with is_main flag', function()
    local res = run('tree')
    assert.is_true(res.ok)
    assert.equals(3, #res.entries)
    local found_main = false
    for _, e in ipairs(res.entries) do
      if e.path == 'thesis.tex' then
        assert.is_true(e.is_main)
        found_main = true
      end
    end
    assert.is_true(found_main)
  end)

  it('compiles, saves compile log, and returns structured diagnostics', function()
    bridge.request = function(method, _, cb)
      assert.equals('compile', method)
      cb(nil, {
        status = 'success',
        buildId = 'build-99',
        clsiServerId = 'clsi-1',
        outputFiles = { { path = 'output.pdf', url = '/project/proj-1/build/build-99/output/output.pdf' } },
        log = '(./thesis.tex\nLaTeX Warning: Citation `foo` undefined on input line 10.\n)',
      })
    end
    overleaf._open_pdf = function(_, _, on_done)
      overleaf._state.pdf_path = tmpdir .. '/overleaf_Prelim.pdf'
      if on_done then on_done(nil) end
    end

    local res = run('compile', { timeout_ms = 5000 })
    assert.is_true(res.ok)
    assert.equals('success', res.status)
    assert.equals('build-99', res.build_id)
    assert.equals(tmpdir .. '/overleaf_Prelim.pdf', res.pdf_path)
    assert.is_not_nil(res.log_path)
    assert.equals(1, vim.fn.filereadable(res.log_path))
    assert.equals(0, #res.errors)
    assert.equals(1, #res.warnings)
  end)

  it('supports main, rename, and delete over dispatch', function()
    bridge.request = function(method, _, cb)
      if method == 'setRootDoc' or method == 'renameEntity' or method == 'deleteEntity' then
        cb(nil, {})
      else
        cb({ message = 'unexpected method: ' .. method })
      end
    end

    local m0 = run('main')
    assert.equals('thesis.tex', m0.main)

    local m1 = run('main', { path = 'Subsections/1_Intro.tex' })
    assert.is_true(m1.ok)
    assert.equals('Subsections/1_Intro.tex', m1.main)

    local r1 = run('rename', { path = 'Subsections/1_Intro.tex', new_name = '1_Introduction.tex' })
    assert.is_true(r1.ok)
    assert.equals('Subsections/1_Introduction.tex', r1.new_path)

    local d1 = run('delete', { path = 'Subsections/1_Introduction.tex' })
    assert.is_true(d1.ok)
    assert.equals('Subsections/1_Introduction.tex', d1.deleted)

    local d2 = run('delete', { path = 'Subsections', recursive = true })
    assert.is_true(d2.ok)
    assert.equals('folder', d2.type)
  end)

  it('keeps session files out of pdf_dir and leaves its permissions alone', function()
    vim.uv.fs_chmod(tmpdir, tonumber('755', 8))
    assert.is_nil(ctl.session_file():find(tmpdir, 1, true))
    assert.is_not_nil(ctl.write_compile_log('Prelim', 'log'))
    assert.equals(tonumber('755', 8), bit.band(vim.uv.fs_stat(tmpdir).mode, tonumber('777', 8)))
  end)

  it('names the log like the PDF and never leaves the download directory', function()
    assert.equals(tmpdir .. '/overleaf_Café: v2.log', ctl.write_compile_log('Café: v2', ''))
    assert.equals(tmpdir .. '/overleaf_passwd.log', ctl.write_compile_log('../../etc/passwd', ''))
  end)

  it('refuses a session directory others can write to', function()
    local state = vim.env.XDG_STATE_HOME
    vim.env.XDG_STATE_HOME = tmpdir
    vim.fn.mkdir(ctl.session_dir(), 'p')
    vim.uv.fs_chmod(ctl.session_dir(), tonumber('777', 8))
    ctl.write_session(overleaf._state)
    local written = vim.uv.fs_stat(ctl.session_file())
    vim.env.XDG_STATE_HOME = state
    assert.is_nil(written)
  end)

  it('never puts the cookie or CSRF token in the session file', function()
    ctl.write_session(overleaf._state)
    local text = table.concat(vim.fn.readfile(ctl.session_file()), '\n')
    ctl.remove_session()
    assert.is_nil(text:find('overleaf_session2', 1, true))
    assert.is_nil(text:find('csrf-1', 1, true))
  end)

  it('parses package warnings, wrapped lines and file:line errors', function()
    local wrapped = "LaTeX Warning: Reference `sec:long' on page 1 undefined on input line 1234."
    wrapped = wrapped:gsub('long', 'long' .. ('x'):rep(79 - #wrapped + 2))
    local res = ctl.parse_log_summary(table.concat({
      '(./main.tex (see the docs)',
      wrapped:sub(1, 79),
      wrapped:sub(80),
      "Package natbib Warning: Citation `k' on page 1 undefined",
      '(natbib)                on input line 9.',
      './ch/a.tex:7: Undefined control sequence.',
      'LaTeX Font Warning: Some font shapes were not available.',
    }, '\n'))
    assert.equals(3, #res.warnings)
    assert.same({ './main.tex', 1234 }, { res.warnings[1].file, res.warnings[1].line })
    assert.same({ './main.tex', 9 }, { res.warnings[2].file, res.warnings[2].line })
    assert.is_truthy(res.warnings[2].message:find('^Package natbib: Citation'))
    assert.same({ { file = './ch/a.tex', line = 7, message = 'Undefined control sequence.' } }, res.errors)
  end)

  it('does not compile while edits are unsent', function()
    local drain = overleaf._drain_edits_async
    overleaf._drain_edits_async = function(_, cb) cb(false, { 'ch/a.tex' }) end
    bridge.request = function() error('nothing may be sent') end
    local res = run('compile')
    overleaf._drain_edits_async = drain
    assert.is_false(res.ok)
    assert.is_truthy(res.error:find('Not compiled.*ch/a%.tex'))
  end)

  it('waits for a mirror upload before compiling', function()
    local order = {}
    sync._uploading['x'] = 'data'
    vim.defer_fn(function()
      table.insert(order, 'uploaded')
      sync._uploading['x'] = nil
    end, 60)
    bridge.request = function(method, _, cb)
      table.insert(order, method)
      cb(nil, { status = 'failure' })
    end
    run('compile')
    assert.same({ 'uploaded', 'compile' }, order)
  end)

  it('marks the PDF of an earlier build as previous when a compile fails', function()
    overleaf._state.pdf_path = '/old.pdf'
    bridge.request = function(_, _, cb) cb(nil, { status = 'failure', log = '! Emergency stop.' }) end
    local res = run('compile')
    assert.is_false(res.ok)
    assert.is_nil(res.pdf_path)
    assert.equals('/old.pdf', res.previous_pdf_path)
    assert.equals(1, #res.errors)
  end)

  it('gives a compile more time than the default request limit', function()
    local limit, params
    bridge.request = function(_, p, cb, timeout_ms)
      limit, params = timeout_ms, p
      cb(nil, { status = 'failure' })
    end
    run('compile', { timeout_ms = 90000 })
    assert.equals(90000, params.timeoutMs)
    assert.is_true(limit > 90000)
  end)

  it('reports a timeout once, and the late reply is ignored', function()
    local reply
    bridge.request = function(_, _, cb) reply = cb end
    local res = run('delete', { path = 'thesis.tex', timeout_ms = 30 })
    assert.is_truthy(res.error:find('no answer within 0.03 s', 1, true))
    reply({ message = 'late' })
  end)

  it('reports the old path when the rename event beats the reply', function()
    bridge.request = function(_, p, cb)
      overleaf._rename_entry(p.entityId, p.newName)
      cb(nil, {})
    end
    local res = run('rename', { path = 'thesis.tex', new_name = 'main.tex' })
    assert.same({ 'thesis.tex', 'main.tex' }, { res.old_path, res.new_path })
  end)

  it('refuses unsafe changes without sending anything', function()
    bridge.request = function() error('nothing may be sent') end
    for _, case in ipairs({
      { 'delete', { path = 'Subsections' }, 'not empty' },
      { 'delete', { path = '' }, 'Not in the project' },
      { 'delete', { path = '/' }, 'relative to the project' },
      { 'delete', { path = '../thesis.tex' }, 'run "tree"' },
      { 'delete', { path = '*' }, 'Not in the project: "*"' },
      { 'rename', { path = 'thesis.tex', new_name = '../x.tex' }, 'Invalid' },
      { 'rename', { path = 'thesis.tex', new_name = '..' }, 'Invalid' },
      { 'rename', { path = 'thesis.tex', new_name = 'a\nb' }, 'Invalid' },
      { 'main', { path = 'Subsections' }, 'is a folder' },
      { 'delete', { path = 'thesis.tex', project_id = 'another' }, 'switched' },
      { 'setup', {}, 'Unknown command' },
    }) do
      local res = run(case[1], case[2])
      assert.is_false(res.ok)
      assert.is_truthy(res.error:find(case[3], 1, true), res.error)
    end
    mode.set(mode.VIEWING)
    for _, cmd in ipairs({ 'delete', 'rename', 'main' }) do
      local res = run(cmd, { path = 'thesis.tex', new_name = 'b.tex' })
      assert.is_truthy(res.error:find('viewing mode', 1, true))
    end
  end)

  it('refuses to rename over a file that is only in the mirror', function()
    local mirror = sync._sync_dir
    vim.fn.writefile({ 'server' }, mirror .. '/thesis.tex')
    vim.fn.writefile({ 'local only' }, mirror .. '/b.tex')
    bridge.request = function() error('nothing may be sent') end
    local res = run('rename', { path = 'thesis.tex', new_name = 'b.tex' })
    assert.is_truthy(res.error:find('move it away first', 1, true))
    assert.same({ 'local only' }, vim.fn.readfile(mirror .. '/b.tex'))
    vim.fn.delete(mirror .. '/b.tex')
    table.insert(project._project_tree, { id = 'b', name = 'b.tex', path = 'b.tex', type = 'doc' })
    res = run('rename', { path = 'thesis.tex', new_name = 'b.tex' })
    assert.is_truthy(res.error:find('b.tex already exists in the project', 1, true))
  end)

  it('never uploads a renamed or deleted image again', function()
    config.setup({ sync_dir = tmpdir .. '/sync', cookie = 'c', sync_new_files = { binary = { 'png' } } })
    local mirror = sync._sync_dir
    for _, name in ipairs({ 'a', 'b' }) do
      vim.fn.writefile({ name }, mirror .. '/' .. name .. '.png')
      table.insert(project._project_tree, { id = name, name = name .. '.png', path = name .. '.png', type = 'file' })
    end
    sync._new_file_state = overleaf._state
    local sent = {}
    bridge.request = function(method, _, cb)
      table.insert(sent, method)
      cb(nil, {})
    end
    assert.is_true(run('rename', { path = 'a.png', new_name = 'c.png' }).ok)
    assert.same({ 'a' }, vim.fn.readfile(mirror .. '/c.png'))
    assert.is_nil(vim.uv.fs_stat(mirror .. '/a.png'))
    assert.is_true(run('delete', { path = 'b.png' }).ok)
    sync.scan_new_files(overleaf._state)
    vim.wait(800, function() return #sent > 2 end)
    assert.same({ 'renameEntity', 'deleteEntity' }, sent)

    -- A different file put in its place is a new one.
    vim.fn.writefile({ 'new b' }, mirror .. '/b.png')
    sync.scan_new_files(overleaf._state)
    vim.wait(2000, function() return #sent > 2 end)
    assert.same({ 'renameEntity', 'deleteEntity', 'uploadFile' }, sent)
  end)

  it('reports a failed upload as held and lists conflict copies', function()
    local path = sync._sync_dir .. '/a.py'
    vim.fn.writefile({ 'x' }, path)
    vim.fn.writefile({ 'mine' }, sync._sync_dir .. '/thesis.tex.overleaf-conflict.1')
    bridge.request = function(method, _, cb)
      if method == 'uploadFile' then return cb({ message = '500' }) end
      cb(nil, { status = 'failure' })
    end
    sync.upload_file({ id = 'p', name = 'a.py', path = 'a.py', type = 'file' }, path, 'x')
    for _, cmd in ipairs({ 'sync-status', 'compile' }) do
      local res = run(cmd)
      assert.same({ 'a.py' }, res.held)
      assert.same({ 'thesis.tex.overleaf-conflict.1' }, res.conflicts)
    end
  end)

  it('does not compile while documents are joining or the first sync runs', function()
    bridge.request = function() error('nothing may be sent') end
    overleaf._state.documents = { d = { _joining = true, flush = function() end, path = 'x' } }
    assert.is_truthy(run('compile', { timeout_ms = 200 }).error)
    overleaf._state.documents = {}
    sync._syncing_all = sync._generation
    assert.is_true(run('sync-status').sending)
    assert.is_truthy(run('compile', { timeout_ms = 200 }).error)
    sync._syncing_all = nil
    assert.is_false(run('sync-status').sending)
  end)

  it('no longer reports a file as held once it is back to the Overleaf text', function()
    local entry = { id = 'p', name = 'a.py', path = 'a.py', type = 'file' }
    local path = sync._sync_dir .. '/a.py'
    vim.fn.writefile({ 'server' }, path)
    sync._files['a.py'] = { entry = entry, content = 'server\n' }
    sync._held[path] = true
    sync._on_file_ref_changed(path, entry)
    assert(vim.wait(2000, function() return #sync.unsent() == 0 end))
    assert.same({}, run('sync-status').held)
    sync._files['a.py'] = nil
  end)

  it('explains failures with their cause and a remedy', function()
    local page = '<!DOCTYPE html><html>' .. ('x'):rep(5000)
    for _, case in ipairs({
      {
        { message = 'Rename failed: 400 ' .. page },
        '400 (Overleaf refused the request; the name may be invalid or taken)',
      },
      { { message = 'Delete failed: 403' }, 'login has expired' },
      { 'Download failed with status 404', 'compile again' },
      { { message = 'Delete failed: 503 ' .. page }, 'try again in a moment' },
      { { message = 'getaddrinfo ENOTFOUND www.overleaf.com' }, 'check the network connection' },
      { { code = 'BRIDGE_DIED', message = 'Bridge process exited' }, 'restarts by itself' },
      { { code = 'TIMEOUT', message = 'renameEntity timed out' }, 'may still finish' },
      { { code = 'X' }, 'Could not rename a.tex: X' },
      { 'EACCES: permission denied', 'Could not rename a.tex: EACCES: permission denied' },
    }) do
      local message = ctl.explain('rename a.tex', case[1])
      assert.is_truthy(message:find('Could not rename a.tex: ', 1, true))
      assert.is_truthy(message:find(case[2], 1, true), message)
      assert.is_nil(message:find('<', 1, true))
      assert.is_true(#message < 500)
    end
  end)

  it('says why a compile made no PDF', function()
    local reply
    bridge.request = function(_, _, cb) cb(nil, reply) end
    reply = { status = 'failure', log = '(./ch/a.tex\n! Undefined control sequence.\nl.7 \\foo' }
    assert.equals(
      'Compile failed (failure): LaTeX produced no PDF; 1 error(s), first: ./ch/a.tex:7: Undefined control sequence.',
      run('compile').error
    )
    reply = { status = 'compile-in-progress' }
    assert.is_truthy(run('compile').error:find('another compile of this project is running', 1, true))
    reply = { status = 'something-new' }
    assert.is_truthy(run('compile').error:find('(something-new)', 1, true))
    reply = { status = 'success', outputFiles = {} }
    assert.is_truthy(run('compile').error:find('no output.pdf was returned', 1, true))
  end)

  it('reports a Lua error after the reply instead of timing out', function()
    local remove = overleaf._remove_entity
    overleaf._remove_entity = function() error('boom') end
    bridge.request = function(_, _, cb)
      vim.schedule(function() cb(nil, {}) end)
    end
    local res = run('delete', { path = 'thesis.tex' })
    overleaf._remove_entity = remove
    assert.is_truthy(res.error:find('Overleaf did delete thesis.tex, but updating Neovim failed.*boom'))
  end)

  it('names what is still unsent', function()
    sync._uploading[sync._sync_dir .. '/fig.png'] = 'data'
    sync._closed_syncs[{}] = 'ch/b.tex'
    assert.same({ 'ch/b.tex', 'fig.png' }, sync.unsent())
    sync._uploading, sync._closed_syncs = {}, {}
  end)

  it('compiles on a server that names no compile node', function()
    bridge.request = function(method, p, cb)
      if method == 'compile' then
        local files = { { path = 'output.pdf', url = '/b/output.pdf' } }
        return cb(nil, { status = 'success', buildId = vim.NIL, clsiServerId = vim.NIL, outputFiles = files })
      end
      assert.is_nil(p.url:find('clsiserverid', 1, true))
      cb(nil, { path = '/new.pdf' })
    end
    config.setup({ pdf_dir = tmpdir, pdf_auto_open = false, cookie = 'c' })
    local res = run('compile')
    assert.is_true(res.ok, res.error)
    assert.equals('/new.pdf', res.pdf_path)
    assert.is_nil(res.build_id)
  end)

  it('reports a Lua error while handling the compile result', function()
    overleaf._open_pdf = function() error('boom') end
    bridge.request = function(_, _, cb) cb(nil, { status = 'success' }) end
    assert.is_truthy(run('compile').error:find('Could not compile: internal error.*boom'))
  end)
end)
