local M = {}

-- At most four repositories are in flight; each worker runs one Git command at a time.
function M.start(plugins, opts, on_result, on_done)
  local next_index, running, finished, completed = 1, 0, 0, false
  local pump
  local function start(plugin)
    local thread, current
    local function resume(...)
      local ok, err = coroutine.resume(thread, ...)
      if not ok then
        on_result(plugin, { status = 'error', current = current, error = tostring(err), message = 'Check failed' })
        running, finished = running - 1, finished + 1
        pump()
      end
    end
    thread = coroutine.create(function()
      local function git(args)
        local argv = { 'git', '--no-optional-locks', '-C', plugin.path }
        vim.list_extend(argv, args)
        local ok, err = pcall(vim.system, argv, {
          text = true,
          timeout = 60000,
          env = { GIT_TERMINAL_PROMPT = '0', GCM_INTERACTIVE = 'never' },
        }, function(result) vim.schedule(function() resume(result) end) end)
        if not ok then error(tostring(err), 0) end
        return coroutine.yield()
      end
      local function required(args, label)
        local result = git(args)
        if result.code ~= 0 then
          local detail = vim.trim((result.stderr or '') .. '\n' .. (result.stdout or ''))
          error(label .. ': ' .. (detail ~= '' and detail or ('Git exited with code ' .. result.code)), 0)
        end
        return vim.trim(result.stdout or '')
      end
      current = required({ 'rev-parse', '--verify', 'HEAD^{commit}' }, 'Cannot read checkout')
      -- Fetch refs only: never checkout, stash, pull, or write the native lockfile.
      if not opts.offline then
        required({ 'fetch', '--quiet', '--tags', '--force', '--no-recurse-submodules', '--',
          plugin.spec.src, '+refs/heads/*:refs/remotes/origin/*' }, 'Fetch failed')
      end
      local version, ref = plugin.spec.version, nil
      if version == nil then
        if opts.offline then
          ref = required({ 'symbolic-ref', 'refs/remotes/origin/HEAD' }, 'Cannot resolve cached default branch')
        else
          local head = required({ 'ls-remote', '--symref', '--', plugin.spec.src, 'HEAD' }, 'Cannot resolve remote default branch')
          local branch = head:match('ref: refs/heads/([^\n\r\t]+)%s+HEAD')
          if not branch then error('Remote HEAD does not identify a default branch', 0) end
          ref = 'refs/remotes/origin/' .. branch
        end
      elseif type(version) == 'string' then
        local branches = required({ 'for-each-ref', '--format=%(refname)', 'refs/remotes/origin/' }, 'Cannot list remote branches')
        local branch = 'refs/remotes/origin/' .. version
        for line in vim.gsplit(branches, '\n') do
          if line == branch then ref = branch; break end
        end
        ref = ref or version
      else
        local tags = required({ 'tag', '--list' }, 'Cannot list version tags')
        local latest
        for tag in vim.gsplit(tags, '\n') do
          local parsed = vim.version.parse(tag, { strict = true })
          if parsed and version:has(parsed) and (not latest or parsed > latest) then
            ref, latest = 'refs/tags/' .. tag, parsed
          end
        end
        if not ref then error('No tags match version constraint ' .. tostring(version) .. '\nAvailable tags:\n' .. tags, 0) end
      end
      local target = required({ 'rev-parse', '--verify', '--end-of-options', ref .. '^{commit}' }, 'Cannot resolve target ' .. ref)
      on_result(plugin, { status = current == target and 'current' or 'update', current = current, target = target,
        message = current == target and 'Up to date' or 'Update available' })
      running, finished = running - 1, finished + 1
      pump()
    end)
    resume()
  end
  pump = function()
    while running < 4 and next_index <= #plugins do
      local plugin = plugins[next_index]
      next_index, running = next_index + 1, running + 1
      start(plugin)
    end
    if finished == #plugins and not completed then completed = true; on_done() end
  end
  pump()
end

return M
