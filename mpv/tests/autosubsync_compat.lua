-- Run with: lua mpv/tests/autosubsync_compat.lua
-- Exercise public menus/messages against an in-memory filesystem and subprocess queue.
local real_io, real_remove, real_rename = io, os.remove, os.rename
local function harness(options)
    local files = {['/media/movie.mkv'] = 'video', ['/media/dialog+100%.srt'] =
        '1\n00:00:01,000 --> 00:00:02,000\n最后一行'}
    local dirs = {['/media'] = true, ['/tmp'] = true}
    local properties = {path = '/media/movie.mkv', ['sub-delay'] = 1, ['secondary-sid'] = 2,
        ['track-list'] = {
            {id = 1, type = 'sub', selected = true, external = true, codec = 'subrip', ['external-filename'] = '/media/dialog+100%.srt'},
            {id = 2, type = 'sub', selected = true, external = false, codec = 'ass', ['ff-index'] = 8},
            {id = 4, type = 'audio', selected = true, external = false, ['ff-index'] = 7},
        }}
    local messages, bindings, events, requests, commands, menus, aborted = {}, {}, {}, {}, {}, {}, {}
    local temp = 0
    local mp = {msg = {info = function() end, warn = function() end, error = function() end}}
    function mp.get_script_name() return 'autosubsync' end
    function mp.get_property(name) return properties[name] end
    function mp.get_property_native(name) return properties[name] end
    function mp.get_property_number(name, fallback) return properties[name] or fallback end
    function mp.get_property_bool(name) return properties[name] or false end
    function mp.set_property_number(name, value) properties[name] = value end
    function mp.osd_message() end
    function mp.register_script_message(name, fn) messages[name] = fn end
    function mp.register_event(name, fn) events[name] = fn end
    function mp.add_key_binding(_, name, fn) bindings[name] = fn end
    function mp.add_forced_key_binding(_, name, fn) bindings[name] = fn end
    function mp.remove_key_binding(name) bindings[name] = nil end
    function mp.commandv(...)
        commands[#commands + 1] = {...}
        return true
    end
    function mp.command_native(command)
        if command[1] == 'normalize-path' then return command[2] end
        if command[1] == 'expand-path' then return command[2]:gsub('^~~', '/config') end
        local args = command.args
        if args[1] == '/usr/bin/mktemp' then
            temp = temp + 1
            local path = args[3]:gsub('XXXXXXXX', tostring(temp))
            dirs[path] = true
            return {status = 0, stdout = path .. '\n'}
        elseif args[1] == '/bin/mkdir' then
            dirs[args[3]] = true
            return {status = 0}
        elseif args[1] == '/bin/link' then
            if files[args[3]] or dirs[args[3]] then return {status = 1} end
            if files[args[2]] then files[args[3]] = files[args[2]]; return {status = 0} end
            return {status = 1, stderr = 'missing output'}
        end
        error('Unexpected subprocess: ' .. tostring(args[1]))
    end
    function mp.command_native_async(command, callback)
        requests[#requests + 1] = {args = command.args, callback = callback}
        return #requests
    end
    function mp.abort_async_command(id) aborted[id] = true end
    local utils = {}
    function utils.join_path(dir, file) return dir:gsub('/$', '') .. '/' .. file end
    function utils.split_path(path) return path:match('^(.-)([^/]*)$') end
    function utils.file_info(path)
        if files[path] then return {is_file = true} end
        if dirs[path] then return {is_dir = true} end
    end
    function utils.parse_json(value) return value end
    local menu = {}
    function menu:new(value)
        value = value or {}
        self.__index = self
        menus[#menus + 1] = value
        return setmetatable(value, self)
    end
    function menu:draw() end
    function menu:erase() end
    function menu:down() self.selected = self.selected % #self.items + 1 end
    function menu:up() self.selected = (self.selected - 2) % #self.items + 1 end
    package.loaded.mp, package.loaded['mp.utils'], package.loaded.menu = mp, utils, menu
    package.loaded['mp.options'] = {read_options = function(config)
        config.audio_subsync_tool, config.altsub_subsync_tool = 'ffsubsync', 'ffsubsync'
        for key, value in pairs(options or {}) do config[key] = value end
    end}
    package.loaded.helpers = nil
    io = {
        open = function(path, mode)
            if mode:sub(1, 1) == 'r' and not files[path] then return nil end
            return {read = function() return files[path] end,
                write = function(self, value) files[path] = value; return self end,
                close = function() return true end}
        end,
        lines = function(path)
            local data, position = assert(files[path]), 1
            return function()
                if position > #data then return nil end
                local ending = data:find('\n', position, true)
                local line = data:sub(position, ending and ending - 1 or #data)
                position = ending and ending + 1 or #data + 1
                return line
            end
        end,
    }
    os.remove = function(path) files[path], dirs[path] = nil, nil; return true end
    os.rename = function(source, target)
        if not files[source] then return nil, 'missing output' end
        files[target], files[source] = files[source], nil
        return true
    end
    dofile('mpv/scripts/autosubsync/autosubsync.lua')
    local h = {files = files, properties = properties, messages = messages, requests = requests,
        commands = commands, events = events, menus = menus, aborted = aborted, dirs = dirs, bindings = bindings}
    function h.choose(index)
        messages['autosubsync-menu']()
        for _ = 2, index do bindings['autosubsync-down']() end
        bindings['autosubsync-Enter']()
    end
    function h.complete(index, text, status)
        local request = requests[index]
        if text then
            local output = request.args[#request.args]
            for i, arg in ipairs(request.args) do if arg == '-o' then output = request.args[i + 1] end end
            files[output] = text
        end
        request.callback(true, {status = status or 0, stderr = ''})
    end
    function h.count(command)
        local count = 0
        for _, value in ipairs(commands) do if value[1] == command then count = count + 1 end end
        return count
    end
    function h.dialog_token()
        for i = #commands, 1, -1 do
            if commands[i][3] == 'select_files' then return commands[i][6] end
        end
        error('Missing native file selector')
    end
    function h.assert_clean()
        for path in pairs(files) do assert(not path:find('.mpv-autosync.', 1, true), 'Leaked temporary file: ' .. path) end
        for path in pairs(dirs) do assert(not path:find('.mpv-autosync.', 1, true), 'Leaked temporary directory: ' .. path) end
    end
    return h
end
package.path = 'mpv/scripts/autosubsync/?.lua;' .. package.path

-- Explicit message entry point matches input.conf; ff-index, literal +/% paths,
-- configured directories and collision-safe publication survive the upgrade.
local h = harness({new_sub_directory = '~~/retimed'})
h.files['/config/retimed/dialog+100%_retimed.srt'] = 'keep me'
h.choose(1)
local args = h.requests[1].args
assert(args[2] == '/media/movie.mkv' and args[4] == '/media/dialog+100%.srt')
assert(args[#args - 1] == '--reference-stream' and args[#args] == '0:7')
h.complete(1, 'retimed')
assert(h.files['/config/retimed/dialog+100%_retimed.srt'] == 'keep me')
assert(h.files['/config/retimed/dialog+100%_retimed_2.srt'] == 'retimed')
assert(h.count('sub-add') == 1 and h.properties['sub-delay'] == 0)
h.assert_clean()

-- A completed job may persist its result but must not affect a changed subtitle.
h = harness()
h.choose(1)
h.properties['sub-delay'] = 2
h.complete(1, 'saved without attachment')
assert(h.files['/media/dialog+100%_retimed.srt'] == 'saved without attachment')
assert(h.count('sub-add') == 0 and h.count('sub-remove') == 0 and h.properties['sub-delay'] == 2)
h.assert_clean()

-- Cancelling or changing media aborts async work; even late success cannot publish.
for _, cancel in ipairs({'message', 'file'}) do
    h = harness()
    h.choose(1)
    if cancel == 'message' then h.messages['autosubsync-cancel']() else h.events['start-file']() end
    assert(h.aborted[1])
    h.complete(1, 'late output')
    assert(not h.files['/media/dialog+100%_retimed.srt'] and h.count('sub-add') == 0)
    h.assert_clean()
end

-- The selected secondary subtitle remains an upstream-supported reference.
h = harness()
h.choose(2)
h.bindings['autosubsync-Enter']()
args = h.requests[1].args
local mapped
for i, arg in ipairs(args) do if arg == '-map' then mapped = args[i + 1] end end
assert(mapped == '0:8')
h.complete(1, 'reference')
assert(#h.requests == 2)
h.complete(2, 'aligned to secondary')
assert(h.files['/media/dialog+100%_retimed.srt'] == 'aligned to secondary')
h.assert_clean()

-- Native dialogs are token-correlated, cancellable, and scoped to media/subtitle.
h = harness()
h.choose(5)
local stale = h.dialog_token()
h.messages['autosubsync-cancel']()
h.choose(5)
local current = h.dialog_token()
assert(current ~= stale)
h.messages.select_files_reply({'/media/dialog+100%.srt'}, stale)
assert(#h.requests == 0)
h.messages.select_files_reply({'/media/dialog+100%.srt'}, current)
assert(#h.requests == 1 and h.requests[1].args[2] == '/media/dialog+100%.srt')
h.messages['autosubsync-cancel']()
h.complete(1, nil, 1)
h.assert_clean()
h = harness()
h.choose(4)
current = h.dialog_token()
h.events['end-file']()
h.messages.select_files_reply({'/media/movie.mkv'}, current)
assert(#h.requests == 0)
h = harness()
h.choose(5)
current = h.dialog_token()
h.properties['track-list'][1].id = 9
h.messages.select_files_reply({'/media/dialog+100%.srt'}, current)
assert(#h.requests == 0)

-- Overwrite is opt-in, staged (never passes the input as output), and reloads
-- the existing track rather than removing the same-id result of a duplicate add.
h = harness({overwrite_old_sub = true})
local original = h.files['/media/dialog+100%.srt']
h.choose(1)
assert(h.requests[1].args[4] ~= h.requests[1].args[6])
assert(h.files['/media/dialog+100%.srt'] == original)
h.complete(1, 'replaced')
assert(h.files['/media/dialog+100%.srt'] == 'replaced')
assert(h.count('sub-reload') == 1 and h.count('sub-remove') == 0 and h.count('sub-add') == 0)
h.assert_clean()
h = harness({overwrite_old_sub = true})
h.choose(1)
h.files['/media/dialog+100%.srt'] = 'edited while synchronizing'
h.complete(1, 'must not replace edit')
assert(h.files['/media/dialog+100%.srt'] == 'edited while synchronizing')
assert(h.count('sub-reload') == 0)
h.assert_clean()
h = harness({overwrite_old_sub = true})
h.choose(1)
original = h.files['/media/dialog+100%.srt']
h.complete(1, nil, 1)
assert(h.files['/media/dialog+100%.srt'] == original and h.count('sub-reload') == 0)
h.assert_clean()

-- Manual export retains an SRT's final cue even without a trailing blank line.
h = harness()
h.choose(3)
local saved = assert(h.files['/media/dialog+100%_manual_timing.srt'])
assert(saved:find('00:00:02,000 --> 00:00:03,000', 1, true) and saved:find('最后一行', 1, true))
assert(h.properties['sub-delay'] == 0)
h.assert_clean()
io, os.remove, os.rename = real_io, real_remove, real_rename
print('autosubsync compatibility regressions passed')
