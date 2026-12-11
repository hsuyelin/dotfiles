-- Run with: lua mpv/tests/danmaku_compat.lua
local requests, timers, aborted, messages = {}, {}, {}, {}
local mp = {}
_G.mp = mp
function mp.command_native_async(command, callback)
    local id = #requests + 1
    requests[id] = {command = command, callback = callback}
    return id
end
function mp.abort_async_command(id) aborted[id] = true end
function mp.add_timeout(_, callback)
    local timer = {callback = callback, alive = true}
    function timer:kill() self.alive = false end
    timers[#timers + 1] = timer
    return timer
end
function mp.register_script_message(name, callback) messages[name] = callback end
function mp.commandv() end
package.loaded.mp = mp
package.loaded['mp.msg'] = {warn = function() end, info = function() end, error = function() end}
package.loaded['mp.utils'] = {}
dofile('mpv/scripts/uosc_danmaku/modules/utils.lua')

-- The upstream pending-work guard includes queued batches, not just subprocesses.
assert(not is_async_running())
local responses, completions = 0, 0
parallel_requests({'first', 'second'}, function(server) return {'curl', server} end,
    function(_, err, out)
        assert(not err and out == 'data')
        responses = responses + 1
    end, function() completions = completions + 1 end, {concurrency = 1})
assert(is_async_running())
timers[1].callback()
requests[1].callback(true, {status = 0, stdout = 'data'})
assert(is_async_running() and responses == 1 and completions == 0)
requests[2].callback(true, {status = 0, stdout = 'data'})
assert(not is_async_running() and responses == 2 and completions == 1)

-- Unload cancels pending work and ignores replies from the previous media file.
local delivered = false
call_cmd_async({'curl', 'stale'}, function() delivered = true end)
assert(is_async_running())
cancel_danmaku_requests()
assert(aborted[3] and not is_async_running())
requests[3].callback(true, {status = 0, stdout = 'late'})
assert(not delivered)

-- Site dispatch matches actual hosts, including short links, not query text.
dofile('mpv/scripts/uosc_danmaku/apis/dandanplay.lua')
load_danmaku_for_bilibili = function() end
load_danmaku_for_bahamut = function() end
load_danmaku_for_mgtv = function() end
load_danmaku_for_iqiyi = function() end
load_danmaku_for_tencent = function() end
load_danmaku_for_youku = function() end
assert(get_site_danmaku_loader('https://b23.tv/abc') == load_danmaku_for_bilibili)
assert(get_site_danmaku_loader('https://ani.gamer.com.tw/animeVideo.php?sn=1') == load_danmaku_for_bahamut)
assert(get_site_danmaku_loader('https://www.iqiyi.com/v_1.html') == load_danmaku_for_iqiyi)
assert(get_site_danmaku_loader('https://example.com/?url=https://bilibili.com') == nil)
assert(get_site_danmaku_loader('https://bilibili.com.example.com/') == nil)
print('danmaku compatibility checks passed')
