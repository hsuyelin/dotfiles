-- Run: lua mpv/tests/utilities_compat.lua
local callback, commands = nil, {}
local props = {platform = 'darwin', path = '/media/no-extension', filename = 'no-extension'}
local mp = {}
_G.mp = mp
function mp.get_property(name, fallback) return props[name] or fallback end
function mp.get_property_native(name, fallback) return props[name] or fallback end
function mp.get_property_number(_, fallback) return fallback end
function mp.register_event() end
function mp.commandv(...) commands[#commands + 1] = {...} end
package.loaded['mp.msg'] = setmetatable({}, {__index = function() return function() end end})
package.loaded['mp.options'] = {read_options = function(_, _, fn) callback = fn end}
local names = {'no-extension', '.episode.mkv', 'episode02.mkv', 'episode10.mkv', 'other.txt'}
package.loaded['mp.utils'] = {
    split_path = function(path) return path:match('^(.-)([^/]*)$') end,
    readdir = function(_, kind)
        if kind == 'dirs' then return {} end
        local out = {}; for i, name in ipairs(names) do out[i] = name end; return out
    end,
    file_info = function() return {is_dir = false} end,
    to_string = tostring,
}
dofile('mpv/scripts/autoload.lua')
local files = {}
scan_dir('/media/', '/media/no-extension', 'ignore', '/', 0, files, EXTENSIONS)
assert(files[1] == '/media/episode02.mkv' and files[2] == '/media/episode10.mkv' and files[3] == '/media/no-extension',
    'Current extensionless file must survive filtering and filenames must sort naturally')
find_and_add_entries()
assert(#commands == 0, 'Unrecognized standalone file must not auto-load neighbors')
props['playback-abort'] = true
props.path, props.filename = '/media/episode02.mkv', 'episode02.mkv'
find_and_add_entries()
assert(#commands == 0, 'Aborted playback must not modify the playlist')
o.ignore_patterns = '^episode'
callback({ignore_patterns = true})
files = {}
scan_dir('/media/', '/media/episode02.mkv', 'ignore', '/', 0, files, EXTENSIONS)
assert(#files == 1 and files[1] == '/media/episode02.mkv', 'Live ignore-pattern changes must preserve the playing file')
print('PASS: autoload current-file preservation, natural order, abort guard and live options')
