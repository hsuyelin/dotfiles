-- stream-cache-proxy.lua
-- Transparently routes HTTP/HTTPS single-file streams through the local Rust
-- shared Range cache proxy so main playback and thumbnail workers can reuse bytes.
-- The daemon may fetch missing container metadata chunks even in cache_only mode.

local mp = require "mp"
local msg = require "mp.msg"
local utils = require "mp.utils"
local options = require "mp.options"

local is_windows = package.config:sub(1, 1) == "\\"
local is_mac = mp.get_property("platform") == "darwin"
local curl_bin = is_windows and "curl.exe" or (is_mac and "/usr/bin/curl" or "curl")

local opts = {
    enabled = true,
    port = 17832,
    max_cache_mb = 1536,
    idle_timeout_secs = 5,
    heartbeat_interval_secs = 30,
    thumb_policy = "cache_only", -- "cache_only" or "on_demand"
    binary_path = is_windows and "~~/bin/mpv-stream-cache.exe" or "~~/bin/mpv-stream-cache",
    main_demuxer_max_bytes = "",
    main_demuxer_max_back_bytes = "",
    prefetch_next = true,
    prefetch_next_mb = 16,
    prefetch_next_idle_mb = 768,
    prefetch_delay_secs = 8,
    prefetch_allow_hosts = "",
    prefetch_deny_hosts = "",
}
options.read_options(opts, "stream_cache_proxy")
if opts.thumb_policy ~= "on_demand" and opts.thumb_policy ~= "cache_only" then
    msg.warn("invalid thumb_policy; using cache_only")
    opts.thumb_policy = "cache_only"
end

local sessions_by_url = {} -- main_url -> { sid, thumb_url, upstream_url, headers, upstream_proxy }
local pending_unregister_sids = {} -- sid -> true (in-flight async DELETE, flushed synchronously on shutdown)
local active_url = nil
local base_url = string.format("http://127.0.0.1:%d", opts.port)

local prefetched_session = nil
local prefetch_timer = nil
local prefetch_pending_url = nil
local prefetch_register_url = nil
local playlist_debounce_timer = nil
local prefetch_gen = 0

local heartbeat_timer = nil
local heartbeat_in_flight = false
local recover_in_flight = false
local recover_gen = 0
local recover_fail_count = 0
local recover_backoff_until = 0
local recover_poll_timer = nil
local recover_reloading_url = nil
local recover_reload_handoff = nil
local pending_recover_resume = nil
local last_recover_reload_at = {}
local last_eof_probe_at = 0
local last_expired_osd_at = -math.huge
local unregister_session
local clear_prefetched_session
local schedule_prefetch_next
local maybe_extend_prefetch_on_idle

local sleep_ms
do
    local ok, ffi = pcall(require, "ffi")
    if ok and package.config:sub(1, 1) == "\\" then
        pcall(ffi.cdef, "void __stdcall Sleep(unsigned long dwMilliseconds);")
        sleep_ms = function(ms)
            ffi.C.Sleep(ms)
        end
    elseif ok then
        local cdef_ok = pcall(ffi.cdef, "int usleep(unsigned int usec);")
        if cdef_ok then
            sleep_ms = function(ms)
                ffi.C.usleep(math.max(0, math.floor(ms * 1000)))
            end
        end
    end
    if not sleep_ms then
        sleep_ms = function(ms)
            local target = mp.get_time() + (ms / 1000)
            while mp.get_time() < target do end
        end
    end
end

-- LuaJIT FFI local loopback (127.0.0.1) HTTP/1.1 fast path to avoid spawning curl subprocesses.
-- Transparently falls back to curl if LuaJIT FFI is unavailable or initialization fails.
local local_http_fast
do
    local ok_ffi, ffi = pcall(require, "ffi")
    local ok_jit, jit_mod = pcall(require, "jit")
    if ok_ffi and ffi and ok_jit and jit_mod then
        local os_name = jit_mod.os
        local init_ok = pcall(function()
            local sock_lib
            local SOL_SOCKET, SO_SNDTIMEO, SO_RCVTIMEO
            local is_win_sock = (os_name == "Windows")
            local is_osx_sock = (os_name == "OSX")
            local is_linux_sock = (os_name == "Linux")
            if not (is_win_sock or is_osx_sock or is_linux_sock) then
                return
            end

            if is_win_sock then
                ffi.cdef[[
                    typedef uintptr_t sc_socket_t;
                    typedef struct {
                        uint16_t sin_family;
                        uint8_t  sin_port[2];
                        uint8_t  sin_addr[4];
                        uint8_t  sin_zero[8];
                    } sc_sockaddr_in;
                    typedef struct {
                        long tv_sec;
                        long tv_usec;
                    } sc_win_timeval;
                    typedef struct {
                        uint32_t    fd_count;
                        sc_socket_t fd_array[64];
                    } sc_win_fd_set;
                    int __stdcall WSAStartup(uint16_t wVersionRequested, void *lpWSAData);
                    int __stdcall WSAGetLastError(void);
                    sc_socket_t __stdcall socket(int af, int type, int protocol);
                    int __stdcall ioctlsocket(sc_socket_t s, long cmd, uint32_t *argp);
                    int __stdcall connect(sc_socket_t s, const void *name, int namelen);
                    int __stdcall select(int nfds, sc_win_fd_set *readfds, sc_win_fd_set *writefds, sc_win_fd_set *exceptfds, const sc_win_timeval *timeout);
                    int __stdcall getsockopt(sc_socket_t s, int level, int optname, void *optval, int *optlen);
                    int __stdcall setsockopt(sc_socket_t s, int level, int optname, const void *optval, int optlen);
                    int __stdcall send(sc_socket_t s, const char *buf, int len, int flags);
                    int __stdcall recv(sc_socket_t s, char *buf, int len, int flags);
                    int __stdcall closesocket(sc_socket_t s);
                ]]
                sock_lib = ffi.load("ws2_32")
                local wsa_buf = ffi.new("uint8_t[512]")
                if sock_lib.WSAStartup(0x0202, wsa_buf) ~= 0 then
                    return
                end
                SOL_SOCKET, SO_SNDTIMEO, SO_RCVTIMEO = 0xFFFF, 0x1005, 0x1006
            elseif is_osx_sock then
                ffi.cdef[[
                    typedef int sc_socket_t;
                    typedef struct {
                        uint8_t sin_len;
                        uint8_t sin_family;
                        uint8_t sin_port[2];
                        uint8_t sin_addr[4];
                        uint8_t sin_zero[8];
                    } sc_sockaddr_in;
                    typedef struct {
                        int64_t tv_sec;
                        int32_t tv_usec;
                        int32_t _pad;
                    } sc_timeval;
                    typedef struct {
                        int   fd;
                        short events;
                        short revents;
                    } sc_pollfd;
                    int socket(int domain, int type, int protocol);
                    int fcntl(int fd, int cmd, ...);
                    int connect(int sockfd, const void *addr, uint32_t addrlen);
                    int poll(sc_pollfd *fds, unsigned long nfds, int timeout);
                    int getsockopt(int sockfd, int level, int optname, void *optval, uint32_t *optlen);
                    int setsockopt(int sockfd, int level, int optname, const void *optval, uint32_t optlen);
                    long send(int sockfd, const void *buf, size_t len, int flags);
                    long recv(int sockfd, void *buf, size_t len, int flags);
                    int close(int fd);
                ]]
                sock_lib = ffi.C
                SOL_SOCKET, SO_SNDTIMEO, SO_RCVTIMEO = 0xFFFF, 0x1005, 0x1006
            else
                ffi.cdef[[
                    typedef int sc_socket_t;
                    typedef struct {
                        uint16_t sin_family;
                        uint8_t  sin_port[2];
                        uint8_t  sin_addr[4];
                        uint8_t  sin_zero[8];
                    } sc_sockaddr_in;
                    typedef struct {
                        long tv_sec;
                        long tv_usec;
                    } sc_timeval;
                    typedef struct {
                        int   fd;
                        short events;
                        short revents;
                    } sc_pollfd;
                    int socket(int domain, int type, int protocol);
                    int fcntl(int fd, int cmd, ...);
                    int connect(int sockfd, const void *addr, uint32_t addrlen);
                    int poll(sc_pollfd *fds, unsigned long nfds, int timeout);
                    int getsockopt(int sockfd, int level, int optname, void *optval, uint32_t *optlen);
                    int setsockopt(int sockfd, int level, int optname, const void *optval, uint32_t optlen);
                    long send(int sockfd, const void *buf, size_t len, int flags);
                    long recv(int sockfd, void *buf, size_t len, int flags);
                    int close(int fd);
                ]]
                sock_lib = ffi.C
                SOL_SOCKET, SO_SNDTIMEO, SO_RCVTIMEO = 1, 21, 20
            end

            local INVALID_SOCK = is_win_sock and ffi.cast("sc_socket_t", -1) or -1
            local SO_ERROR = is_linux_sock and 4 or 0x1007
            local FIONBIO = -2147195266 -- 0x8004667E as signed 32-bit long
            local O_NONBLOCK = is_osx_sock and 0x0004 or 0x0800
            local send_flags = is_linux_sock and 0x4000 or 0 -- MSG_NOSIGNAL on Linux
            local function close_sock(s)
                if is_win_sock then sock_lib.closesocket(s) else sock_lib.close(s) end
            end

            local function connect_with_timeout(s, addr, addr_len, t_ms)
                if is_win_sock then
                    local mode = ffi.new("uint32_t[1]", 1)
                    if sock_lib.ioctlsocket(s, FIONBIO, mode) ~= 0 then
                        return false
                    end
                    local rc = sock_lib.connect(s, addr, addr_len)
                    if rc ~= 0 then
                        local werr = sock_lib.WSAGetLastError()
                        if werr ~= 10035 then -- WSAEWOULDBLOCK
                            return false
                        end
                        local wfds = ffi.new("sc_win_fd_set")
                        local efds = ffi.new("sc_win_fd_set")
                        wfds.fd_count = 1
                        wfds.fd_array[0] = s
                        efds.fd_count = 1
                        efds.fd_array[0] = s
                        local tv = ffi.new("sc_win_timeval")
                        tv.tv_sec = math.floor(t_ms / 1000)
                        tv.tv_usec = (t_ms % 1000) * 1000
                        local sres = sock_lib.select(0, nil, wfds, efds, tv)
                        if sres <= 0 or efds.fd_count > 0 or wfds.fd_count == 0 then
                            return false
                        end
                        local so_err = ffi.new("int[1]", 0)
                        local so_len = ffi.new("int[1]", 4)
                        if sock_lib.getsockopt(s, SOL_SOCKET, SO_ERROR, so_err, so_len) ~= 0 or so_err[0] ~= 0 then
                            return false
                        end
                    end
                    mode[0] = 0
                    sock_lib.ioctlsocket(s, FIONBIO, mode)
                    return true
                else
                    local flags = sock_lib.fcntl(s, 3) -- F_GETFL
                    if flags < 0 then return false end
                    if sock_lib.fcntl(s, 4, ffi.cast("int", bit.bor(flags, O_NONBLOCK))) ~= 0 then -- F_SETFL
                        return false
                    end
                    local rc = sock_lib.connect(s, addr, addr_len)
                    if rc ~= 0 then
                        local err = ffi.errno()
                        local EINPROGRESS = is_osx_sock and 36 or 115
                        if err ~= EINPROGRESS then
                            return false
                        end
                        local pfd = ffi.new("sc_pollfd[1]")
                        pfd[0].fd = s
                        pfd[0].events = 4 -- POLLOUT
                        pfd[0].revents = 0
                        local pres = sock_lib.poll(pfd, 1, t_ms)
                        if pres <= 0 or bit.band(pfd[0].revents, 4) == 0 then
                            return false
                        end
                        local so_err = ffi.new("int[1]", 0)
                        local so_len = ffi.new("uint32_t[1]", 4)
                        if sock_lib.getsockopt(s, SOL_SOCKET, SO_ERROR, so_err, so_len) ~= 0 or so_err[0] ~= 0 then
                            return false
                        end
                    end
                    sock_lib.fcntl(s, 4, ffi.cast("int", flags))
                    return true
                end
            end

            local function decode_chunked(raw)
                local out = {}
                local pos = 1
                local len = #raw
                while pos <= len do
                    local crlf = raw:find("\r\n", pos, true)
                    if not crlf then break end
                    local hex = raw:sub(pos, crlf - 1):match("^%s*([0-9a-fA-F]+)")
                    local sz = hex and tonumber(hex, 16)
                    if not sz or sz == 0 then break end
                    local data_start = crlf + 2
                    local data_end = data_start + sz - 1
                    if data_end > len then break end
                    out[#out + 1] = raw:sub(data_start, data_end)
                    pos = data_end + 3
                end
                return table.concat(out)
            end

            local_http_fast = function(method, path, body_data, extra_headers, timeout_ms, include_headers, append_code_fmt)
                local s = sock_lib.socket(2, 1, 6) -- AF_INET, SOCK_STREAM, IPPROTO_TCP
                if s == INVALID_SOCK or (not is_win_sock and s < 0) then
                    return nil
                end

                local t_ms = math.max(50, math.min(math.floor(timeout_ms or 350), 600))
                if is_win_sock then
                    local tv = ffi.new("uint32_t[1]", t_ms)
                    sock_lib.setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, tv, 4)
                    sock_lib.setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, tv, 4)
                else
                    local tv = ffi.new("sc_timeval")
                    tv.tv_sec = math.floor(t_ms / 1000)
                    tv.tv_usec = (t_ms % 1000) * 1000
                    sock_lib.setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, tv, ffi.sizeof(tv))
                    sock_lib.setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, tv, ffi.sizeof(tv))
                end

                if is_osx_sock and sock_lib.setsockopt(s, SOL_SOCKET, 0x1022, ffi.new("int[1]", 1), 4) ~= 0 then
                    close_sock(s) -- SO_NOSIGPIPE is required before writing to a daemon that may exit.
                    return nil
                end
                local addr = ffi.new("sc_sockaddr_in")
                if is_osx_sock then addr.sin_len = 16 end
                addr.sin_family = 2 -- AF_INET
                local port_num = tonumber(opts.port) or 17832
                addr.sin_port[0] = math.floor(port_num / 256) % 256
                addr.sin_port[1] = port_num % 256
                addr.sin_addr[0] = 127
                addr.sin_addr[1] = 0
                addr.sin_addr[2] = 0
                addr.sin_addr[3] = 1

                if not connect_with_timeout(s, addr, ffi.sizeof(addr), t_ms) then
                    close_sock(s)
                    return { status = 7, stdout = "", stderr = "connect failed" }
                end

                local body = body_data or ""
                local lines = {
                    string.format("%s %s HTTP/1.1", method or "GET", path),
                    string.format("Host: 127.0.0.1:%d", port_num),
                    "Connection: close",
                }
                for _, h in ipairs(extra_headers or {}) do
                    lines[#lines + 1] = h
                end
                if body_data ~= nil then
                    lines[#lines + 1] = string.format("Content-Length: %d", #body)
                end
                local req_str = table.concat(lines, "\r\n") .. "\r\n\r\n" .. body

                local sent = 0
                local total = #req_str
                local req_ptr = ffi.cast("const char*", req_str)
                while sent < total do
                    local n = tonumber(sock_lib.send(s, req_ptr + sent, total - sent, send_flags))
                    if not n or n <= 0 then
                        close_sock(s)
                        return { status = 55, stdout = "", stderr = "send failed" }
                    end
                    sent = sent + n
                end

                local chunks = {}
                local buf = ffi.new("char[8192]")
                while true do
                    local n = tonumber(sock_lib.recv(s, buf, 8192, 0))
                    if not n or n <= 0 then break end
                    chunks[#chunks + 1] = ffi.string(buf, n)
                end
                close_sock(s)

                local raw = table.concat(chunks)
                local hdr_end = raw:find("\r\n\r\n", 1, true)
                if not hdr_end then
                    return { status = 52, stdout = "", stderr = "empty reply" }
                end
                local hdr_block = raw:sub(1, hdr_end - 1)
                local resp_body = raw:sub(hdr_end + 4)
                local http_code = hdr_block:match("^HTTP/%d%.%d%s+(%d%d%d)") or "000"
                if hdr_block:lower():find("transfer-encoding:%s*chunked") then
                    resp_body = decode_chunked(resp_body)
                end

                local out = include_headers and (hdr_block .. "\r\n\r\n" .. resp_body) or resp_body
                if append_code_fmt then
                    local suffix = append_code_fmt:gsub("%%{http_code}", http_code)
                    out = out .. suffix
                end
                return { status = 0, stdout = out, stderr = "" }
            end
        end)
        if not init_ok then
            local_http_fast = nil
        end
    end
end

local function try_local_http_from_curl_args(args, body_data)
    if not local_http_fast then return nil end
    local method = (body_data ~= nil) and "POST" or "GET"
    local timeout_ms = 350
    local extra_headers = {}
    local include_headers = false
    local append_code_fmt = nil
    local target_url = nil

    local i = 1
    while i <= #args do
        local a = args[i]
        if a == "--max-time" and args[i + 1] then
            local sec = tonumber(args[i + 1])
            if sec then timeout_ms = math.floor(sec * 1000) end
            i = i + 2
        elseif a == "-X" and args[i + 1] then
            method = args[i + 1]
            i = i + 2
        elseif a == "-H" and args[i + 1] then
            extra_headers[#extra_headers + 1] = args[i + 1]
            i = i + 2
        elseif a == "-i" then
            include_headers = true
            i = i + 1
        elseif a == "-w" and args[i + 1] then
            append_code_fmt = args[i + 1]
            i = i + 2
        elseif type(a) == "string" and a:sub(1, #base_url) == base_url then
            target_url = a
            i = i + 1
        else
            return nil -- Unknown curl flag: let curl handle it
        end
    end

    if not target_url then return nil end
    local path = target_url:sub(#base_url + 1)
    if path == "" then path = "/" end
    local ok, res = pcall(local_http_fast, method, path, body_data, extra_headers, timeout_ms, include_headers, append_code_fmt)
    if not ok then
        return nil
    end
    return res
end

local function curl_request(args, body_data)
    -- Keep local API calls out of the user's curlrc and out of temporary files.
    local cmd = { curl_bin, "-q", "--noproxy", "*", "-sS" }
    local stdin_data
    if body_data ~= nil then
        cmd[#cmd + 1] = is_windows and "--data-raw" or "--data-binary"
        cmd[#cmd + 1] = is_windows and body_data or "@-"
        if not is_windows then stdin_data = body_data end
    end
    for _, a in ipairs(args) do
        cmd[#cmd + 1] = a
    end
    return {
        name = "subprocess",
        args = cmd,
        stdin_data = stdin_data,
        playback_only = false,
        capture_size = 32 * 1024,
    }
end

local function run_curl(args, body_data)
    local fast_res = try_local_http_from_curl_args(args, body_data)
    if fast_res ~= nil then
        return fast_res
    end
    local req = curl_request(args, body_data)
    req.capture_stdout = true
    req.capture_stderr = true
    return mp.command_native(req)
end

local function run_curl_async(args, body_data, opts_extra, callback)
    -- The FFI socket path is synchronous; keep background API work off the script event loop.
    local req = curl_request(args, body_data)
    if opts_extra then
        for k, v in pairs(opts_extra) do
            req[k] = v
        end
    end
    mp.command_native_async(req, callback or function() end)
end

local function parse_register_response(res)
    if not res or res.status ~= 0 or not res.stdout then return nil end
    local parsed = utils.parse_json(res.stdout)
    if type(parsed) ~= "table" or type(parsed.sid) ~= "number"
        or parsed.sid < 1 or parsed.sid >= 2^53 or parsed.sid % 1 ~= 0 then
        return nil
    end
    local session_url = base_url .. "/stream/" .. string.format("%.0f", parsed.sid)
    if parsed.main_url ~= session_url .. "?role=main" or parsed.thumb_url ~= session_url .. "?role=thumb" then
        return nil
    end
    return parsed
end

local function is_proxy_healthy()
    local res = run_curl({ "--max-time", "0.25", base_url .. "/api/health" })
    local data = res and res.status == 0 and res.stdout and utils.parse_json(res.stdout)
    return type(data) == "table" and data.status == "ok"
        and type(data.sessions) == "number" and type(data.max_cache_bytes) == "number"
end

local function spawn_proxy_daemon()
    local bin = mp.command_native({ "expand-path", opts.binary_path })
    local info = bin and utils.file_info(bin)
    if not info or not info.is_file then
        msg.warn("stream-cache binary not found: " .. tostring(bin))
        return false
    end
    local result, err = mp.command_native({
        name = "subprocess",
        args = {
            bin,
            "--port", tostring(opts.port),
            "--max-cache-mb", tostring(opts.max_cache_mb),
            "--idle-timeout-secs", tostring(opts.idle_timeout_secs),
        },
        detach = true,
        playback_only = false,
    })
    if not result or result.status ~= 0 then
        msg.warn("could not start mpv-stream-cache: " .. tostring(err or result.error_string))
        return false
    end
    msg.info("starting mpv-stream-cache daemon on port " .. tostring(opts.port))
    return true
end

local function ensure_proxy_running()
    if is_proxy_healthy() then return true end
    if not spawn_proxy_daemon() then return false end
    local deadline = mp.get_time() + 1.2
    repeat
        sleep_ms(30)
        if is_proxy_healthy() then return true end
    until mp.get_time() >= deadline
    msg.warn("mpv-stream-cache failed to become healthy in time")
    return false
end

local PROXY_STREAM_LAVF_O = "reconnect=1,reconnect_streamed=1,reconnect_on_network_error=1,reconnect_delay_max=5"
local PROXY_BYPASS_LAVF_O = "http_proxy=" -- an explicit AVOption overrides FFmpeg's http_proxy environment variable
local bypass_curl_backend = (os.getenv("http_proxy") or "") ~= "" or (os.getenv("all_proxy") or "") ~= ""
    or (os.getenv("ALL_PROXY") or "") ~= ""

local function apply_proxy_reconnect_opts()
    if bypass_curl_backend and mp.get_property_native("options/curl-enabled") ~= nil then
        -- mpv 0.42's libcurl backend inherits the proxy when http-proxy is empty.
        mp.set_property("file-local-options/curl-enabled", "no")
    end
    local existing = mp.get_property("stream-lavf-o") or ""
    local proxy_opts = existing:find("reconnect=", 1, true) and PROXY_BYPASS_LAVF_O
        or (PROXY_STREAM_LAVF_O .. "," .. PROXY_BYPASS_LAVF_O)
    mp.set_property("file-local-options/stream-lavf-o", existing == "" and proxy_opts or (existing .. "," .. proxy_opts))
end

local function is_premature_eof(cache_state)
    local cs = cache_state or mp.get_property_native("demuxer-cache-state")
    if type(cs) ~= "table" or cs["eof"] ~= true then
        return false
    end
    local dur = mp.get_property_number("duration", 0) or 0
    if dur <= 30 then
        return false
    end
    local pos = mp.get_property_number("time-pos", 0) or 0
    return (dur - pos) > 15
end

local function publish_session(entry)
    mp.set_property("user-data/stream-cache/thumb-policy", entry.thumb_policy)
    mp.set_property("user-data/stream-cache/sid", tostring(entry.sid))
    mp.set_property("user-data/stream-cache/thumb-url", entry.thumb_url)
end

local function stop_heartbeat()
    recover_gen = recover_gen + 1
    if heartbeat_timer then
        heartbeat_timer:kill()
        heartbeat_timer = nil
    end
    if recover_poll_timer then
        recover_poll_timer:kill()
        recover_poll_timer = nil
    end
    recover_in_flight = false
    recover_fail_count = 0
    recover_backoff_until = 0
end

local function recover_active_session(expected_url, need_restart_daemon)
    if recover_in_flight then return end
    if not expected_url or active_url ~= expected_url then return end
    local entry = sessions_by_url[expected_url]
    if not entry or not entry.upstream_url then return end

    local now = mp.get_time()
    if now < recover_backoff_until then
        return
    end

    recover_gen = recover_gen + 1
    local my_gen = recover_gen
    recover_in_flight = true
    local daemon_spawned = false

    local function fail_recovery(reason)
        if my_gen ~= recover_gen then return end
        if recover_poll_timer then
            recover_poll_timer:kill()
            recover_poll_timer = nil
        end
        recover_in_flight = false
        recover_fail_count = recover_fail_count + 1
        local delay = math.min(60, 5 * (2 ^ math.min(recover_fail_count - 1, 4)))
        recover_backoff_until = mp.get_time() + delay
        msg.warn(string.format(
            "stream-cache session recovery failed (%s, attempt=%d, backoff=%ds)",
            tostring(reason), recover_fail_count, delay
        ))
    end

    local function attempt_register(remaining_attempts)
        if my_gen ~= recover_gen then
            return
        end
        if active_url ~= expected_url or sessions_by_url[expected_url] ~= entry then
            recover_in_flight = false
            return
        end

        local payload = {
            url = entry.upstream_url,
            headers = entry.headers or {},
            thumb_policy = opts.thumb_policy,
            preferred_sid = entry.sid,
        }
        if entry.upstream_proxy ~= nil then
            payload.upstream_proxy = entry.upstream_proxy
        end

        local body, err = utils.format_json(payload)
        if not body then
            fail_recovery("json_encode:" .. tostring(err))
            return
        end

        run_curl_async({
            "--max-time", "3",
            "-X", "POST",
            "-H", "Content-Type: application/json",
            base_url .. "/api/register",
        }, body, {
            capture_stdout = true,
            capture_stderr = true,
        }, function(success, res)
            local parsed = success and parse_register_response(res)

            if my_gen ~= recover_gen or active_url ~= expected_url or sessions_by_url[expected_url] ~= entry then
                if parsed and parsed.sid and unregister_session then
                    unregister_session(parsed.sid, false)
                end
                if my_gen == recover_gen then
                    recover_in_flight = false
                end
                return
            end

            if parsed then
                local new_main = parsed.main_url
                entry.sid = parsed.sid
                entry.thumb_url = parsed.thumb_url
                entry.thumb_policy = payload.thumb_policy
                if new_main ~= expected_url then
                    sessions_by_url[expected_url] = nil
                    sessions_by_url[new_main] = entry
                    active_url = new_main
                end
                publish_session(entry)
                recover_in_flight = false
                recover_fail_count = 0
                recover_backoff_until = 0
                msg.warn(string.format(
                    "stream-cache session recovered (sid=%s, policy=%s)",
                    tostring(parsed.sid), opts.thumb_policy
                ))
                -- Re-registration creates a new cache session even if it reuses the old SID.
                -- Reopen the demuxer in place without changing the playlist.
                local now_reload = mp.get_time()
                local last_reload = last_recover_reload_at[entry.upstream_url] or -math.huge
                if (now_reload - last_reload) >= 15 then
                    local cur_pos = mp.get_property_number("time-pos")
                    local was_paused = mp.get_property_bool("pause", false)
                    local pl_pos = mp.get_property_number("playlist-playing-pos", -1)
                    last_recover_reload_at[entry.upstream_url] = now_reload
                    recover_reloading_url = new_main
                    local playlist_id = pl_pos >= 0 and mp.get_property_number("playlist/" .. pl_pos .. "/id")
                    if playlist_id then
                        recover_reload_handoff = {
                            main_url = new_main,
                            playlist_id = playlist_id,
                            pos = cur_pos,
                            pause = was_paused,
                            ts = now_reload,
                        }
                        if not mp.commandv("playlist-play-index", pl_pos) then
                            recover_reloading_url, recover_reload_handoff = nil, nil
                        end
                    else
                        local reload_opts = {
                            ["ytdl"] = "no",
                            ["http-proxy"] = "",
                            ["prefetch-playlist"] = "no",
                            ["stream-lavf-o"] = PROXY_STREAM_LAVF_O .. "," .. PROXY_BYPASS_LAVF_O,
                        }
                        if bypass_curl_backend and mp.get_property_native("options/curl-enabled") ~= nil then
                            reload_opts["curl-enabled"] = "no"
                        end
                        if cur_pos and cur_pos > 0.5 then
                            reload_opts["start"] = string.format("%.3f", cur_pos)
                        end
                        pending_recover_resume = {
                            main_url = new_main,
                            pos = cur_pos,
                            pause = was_paused,
                            ts = now_reload,
                        }
                        mp.command_native({
                            name = "loadfile",
                            url = new_main,
                            flags = "replace",
                            options = reload_opts,
                        })
                    end
                end
                if schedule_prefetch_next then
                    schedule_prefetch_next()
                end
                return
            end

            if remaining_attempts > 1 then
                if not daemon_spawned then
                    if clear_prefetched_session then
                        clear_prefetched_session(false)
                    end
                    daemon_spawned = is_proxy_healthy() or spawn_proxy_daemon()
                end
                if recover_poll_timer then
                    recover_poll_timer:kill()
                end
                recover_poll_timer = mp.add_timeout(0.35, function()
                    if my_gen ~= recover_gen then return end
                    recover_poll_timer = nil
                    attempt_register(remaining_attempts - 1)
                end)
            else
                fail_recovery("register_status=" .. tostring(res and res.status))
            end
        end)
    end

    if need_restart_daemon then
        if clear_prefetched_session then
            clear_prefetched_session(false)
        end
        daemon_spawned = is_proxy_healthy() or spawn_proxy_daemon()
        if not daemon_spawned then
            fail_recovery("daemon_unavailable")
            return
        end
        recover_poll_timer = mp.add_timeout(0.35, function()
            if my_gen ~= recover_gen then return end
            recover_poll_timer = nil
            attempt_register(5)
        end)
    else
        attempt_register(2)
    end
end

local function extract_header(raw, target_name)
    if not raw or raw == "" then
        return nil
    end
    local target_lower = target_name:lower()
    for line in raw:gmatch("[^\r\n]+") do
        local k, v = line:match("^([^:]+):%s*(.-)%s*$")
        if k and k:lower() == target_lower and v ~= "" then
            return v
        end
    end
    return nil
end

local function prefetched_matches_url(pf, url)
    return pf and url and (pf.upstream_url == url or pf.resolved_url == url)
end

local function send_heartbeat()
    if not active_url or heartbeat_in_flight or recover_in_flight then
        return
    end
    local expected_url = active_url
    local entry = sessions_by_url[expected_url]
    if not entry or not entry.sid then
        return
    end
    local sid = entry.sid
    heartbeat_in_flight = true
    run_curl_async({
        "--max-time", "2",
        "-i",
        "-w", "\n%{http_code}",
        "-X", "POST",
        base_url .. "/api/session/" .. tostring(sid) .. "/heartbeat",
    }, nil, { capture_stdout = true, capture_stderr = true }, function(success, res)
        heartbeat_in_flight = false
        if active_url ~= expected_url or sessions_by_url[expected_url] ~= entry or entry.sid ~= sid then
            return
        end
        local http_code = res and res.stdout and res.stdout:match("(%d%d%d)%s*$")
        if success and res and res.status == 0 and (http_code == "204" or http_code == "200") then
            recover_fail_count = 0
            recover_backoff_until = 0
            local expired_code = extract_header(res.stdout, "X-Upstream-Expired")
            if expired_code and expired_code ~= "" then
                local now = mp.get_time()
                if (now - last_expired_osd_at) >= 60 then
                    last_expired_osd_at = now
                    msg.warn(string.format(
                        "stream-cache upstream link expired (sid=%s, http=%s)",
                        tostring(sid), tostring(expired_code)
                    ))
                    mp.osd_message(
                        string.format("上游直链可能已过期 (HTTP %s)，请重新从媒体服务器打开", expired_code),
                        5
                    )
                end
            end
            return
        end
        if http_code == "404" then
            msg.warn(string.format(
                "stream-cache heartbeat got 404 for sid=%s, attempting session recovery",
                tostring(sid)
            ))
            recover_active_session(expected_url, false)
        else
            msg.warn(string.format(
                "stream-cache heartbeat failed for sid=%s (status=%s, http=%s), attempting daemon & session recovery",
                tostring(sid), tostring(res and res.status), tostring(http_code)
            ))
            recover_active_session(expected_url, true)
        end
    end)

    -- Keep prefetched next-episode session alive without triggering recovery storms
    if prefetched_session and prefetched_session.sid then
        local pf_entry = prefetched_session
        local pf_sid = pf_entry.sid
        run_curl_async({
            "--max-time", "2",
            "-i",
            "-w", "\n%{http_code}",
            "-X", "POST",
            base_url .. "/api/session/" .. tostring(pf_sid) .. "/heartbeat",
        }, nil, { capture_stdout = true, capture_stderr = true }, function(success, res)
            if prefetched_session ~= pf_entry or pf_entry.sid ~= pf_sid then
                return
            end
            local http_code = res and res.stdout and res.stdout:match("(%d%d%d)%s*$")
            if success and res and res.status == 0 and (http_code == "204" or http_code == "200") then
                local resolved = extract_header(res.stdout, "X-Resolved-Url")
                if resolved and resolved ~= "" and pf_entry.resolved_url ~= resolved then
                    pf_entry.resolved_url = resolved
                    msg.verbose(string.format(
                        "prefetched session resolved URL updated (sid=%s)",
                        tostring(pf_sid)
                    ))
                end
                return
            end
            msg.info(string.format(
                "prefetched session heartbeat failed (sid=%s, status=%s, http=%s), clearing",
                tostring(pf_sid), tostring(res and res.status), tostring(http_code)
            ))
            clear_prefetched_session(false)
        end)
    end
end

local function start_heartbeat()
    local interval = tonumber(opts.heartbeat_interval_secs) or 30
    if interval <= 0 or not active_url then
        return
    end
    if heartbeat_timer then
        heartbeat_timer:kill()
        heartbeat_timer = nil
    end
    heartbeat_timer = mp.add_periodic_timer(interval, send_heartbeat)
end

unregister_session = function(sid, sync)
    if not sid then return end
    if sync then
        pending_unregister_sids[sid] = nil
        run_curl({ "--max-time", "0.5", "-X", "DELETE", base_url .. "/api/unregister/" .. tostring(sid) })
        return
    end
    pending_unregister_sids[sid] = true
    run_curl_async({
        "--max-time", "1",
        "-X", "DELETE", base_url .. "/api/unregister/" .. tostring(sid),
    }, nil, nil, function()
        pending_unregister_sids[sid] = nil
    end)
end

local function release_url_session(url, sync)
    if not url then return end
    local entry = sessions_by_url[url]
    if entry then
        sessions_by_url[url] = nil
        unregister_session(entry.sid, sync)
    end
    if active_url == url then
        active_url = nil
        last_expired_osd_at = -math.huge
        stop_heartbeat()
        mp.set_property("user-data/stream-cache/thumb-url", "")
        mp.set_property("user-data/stream-cache/sid", "")
        mp.set_property("user-data/stream-cache/thumb-policy", "")
    end
end

local function clear_prefetch_timer()
    prefetch_pending_url = nil
    if prefetch_timer then
        prefetch_timer:kill()
        prefetch_timer = nil
    end
end

local function clear_playlist_debounce_timer()
    if playlist_debounce_timer then
        playlist_debounce_timer:kill()
        playlist_debounce_timer = nil
    end
end

clear_prefetched_session = function(sync)
    prefetch_gen = prefetch_gen + 1
    prefetch_register_url = nil
    clear_prefetch_timer()
    if prefetched_session then
        local sid = prefetched_session.sid
        prefetched_session = nil
        unregister_session(sid, sync)
    end
end

local function release_all_sessions(sync)
    stop_heartbeat()
    clear_playlist_debounce_timer()
    clear_prefetched_session(sync)
    for url, entry in pairs(sessions_by_url) do
        sessions_by_url[url] = nil
        unregister_session(entry.sid, sync)
    end
    local pending_list = {}
    for sid in pairs(pending_unregister_sids) do
        pending_list[#pending_list + 1] = sid
    end
    for _, sid in ipairs(pending_list) do
        unregister_session(sid, sync)
    end
    active_url = nil
    mp.set_property("user-data/stream-cache/thumb-url", "")
    mp.set_property("user-data/stream-cache/sid", "")
    mp.set_property("user-data/stream-cache/thumb-policy", "")
end

local function should_proxy_url(url)
    if type(url) ~= "string" or not url:match("^https?://") then
        return false
    end
    -- Avoid proxying our own proxy URL
    if url:find(base_url .. "/", 1, true) == 1 then
        return false
    end
    -- Skip segmented playlist formats (HLS / DASH manifests)
    local path_no_query = url:match("^([^?#]+)") or url
    local lower = path_no_query:lower()
    if lower:match("%.m3u8$") or lower:match("%.mpd$") then
        return false
    end
    return true
end

local function extract_url_host(url)
    if type(url) ~= "string" then return nil end
    local authority = url:match("^https?://([^/?#]+)")
    if not authority then return nil end
    -- Strip optional userinfo@
    authority = authority:gsub("^[^@]+@", "")
    -- IPv6 literal [::1]:port or hostname:port
    local host = authority:match("^%[([^%]]+)%]") or authority:match("^([^:]+)")
    return host and host:lower() or nil
end

local function parse_host_rules(csv)
    local rules = {}
    if type(csv) ~= "string" or csv == "" then
        return rules
    end
    for item in csv:gmatch("[^,;]+") do
        local r = item:match("^%s*(.-)%s*$"):lower()
        r = r:gsub("^%*+%.", ""):gsub("^%.", "")
        if r ~= "" then
            rules[#rules + 1] = r
        end
    end
    return rules
end

local function host_matches_any(host, rules)
    if not host or #rules == 0 then
        return false
    end
    for _, rule in ipairs(rules) do
        if host == rule or host:sub(-(#rule + 1)) == ("." .. rule) then
            return true
        end
    end
    return false
end

local prefetch_allow_rules = parse_host_rules(opts.prefetch_allow_hosts)
local prefetch_deny_rules = parse_host_rules(opts.prefetch_deny_hosts)

local function is_prefetch_allowed_for_urls(next_url, active_upstream_url)
    local next_host = extract_url_host(next_url)
    local active_host = extract_url_host(active_upstream_url)
    if host_matches_any(next_host, prefetch_deny_rules) or host_matches_any(active_host, prefetch_deny_rules) then
        return false
    end
    if #prefetch_allow_rules > 0 then
        return host_matches_any(next_host, prefetch_allow_rules)
    end
    return true
end

local function collect_headers()
    local headers = {}
    local ua = mp.get_property("user-agent")
    if ua and ua ~= "" then
        headers["User-Agent"] = ua
    end
    local ref = mp.get_property("referrer")
    if ref and ref ~= "" then
        headers["Referer"] = ref
    end
    local fields = mp.get_property_native("http-header-fields")
    if type(fields) == "table" then
        for _, line in ipairs(fields) do
            local k, v = line:match("^%s*([^:]+):%s*(.-)%s*$")
            if k and v and k ~= "" then
                headers[k] = v
            end
        end
    end
    return headers
end

maybe_extend_prefetch_on_idle = function()
    if not opts.enabled or not opts.prefetch_next or not active_url then
        return
    end
    local pf = prefetched_session
    if not pf or not pf.prefetch_accepted or pf.idle_extended then
        return
    end
    local stage1_mb = tonumber(opts.prefetch_next_mb) or 16
    local stage2_mb = tonumber(opts.prefetch_next_idle_mb) or 0
    if stage2_mb <= 0 or stage2_mb <= stage1_mb then
        return
    end
    if not mp.get_property_bool("demuxer-cache-idle", false) then
        return
    end
    pf.idle_extended = true
    local pf_sid = pf.sid
    local pf_body = utils.format_json({
        head_mb = stage2_mb,
        tail_mb = 2,
    }) or "{}"
    msg.info(string.format(
        "demuxer cache idle, extending next-episode prefetch (sid=%s, head=%dMiB, tail=2MiB)",
        tostring(pf_sid), stage2_mb
    ))
    run_curl_async({
        "--max-time", "3",
        "-X", "POST",
        "-H", "Content-Type: application/json",
        base_url .. "/api/session/" .. tostring(pf_sid) .. "/prefetch",
    }, pf_body, nil, nil)
end

local function start_prefetch_next()
    if not opts.enabled or not opts.prefetch_next or not active_url then
        return
    end
    local active_entry = sessions_by_url[active_url]
    if not active_entry then
        return
    end
    local pos = mp.get_property_number("playlist-pos")
    local playlist = mp.get_property_native("playlist")
    if not pos or pos < 0 or type(playlist) ~= "table" then
        clear_prefetched_session(false)
        return
    end
    -- Read-only lookup: never mutate mpv playlist entries (preserves external progress trackers)
    local next_item = playlist[pos + 2]
    local next_url = next_item and next_item.filename
    if prefetch_register_url == next_url and next_url ~= nil then return end
    if not next_url or next_url == "" or not should_proxy_url(next_url) then
        clear_prefetched_session(false)
        return
    end
    if not is_prefetch_allowed_for_urls(next_url, active_entry.upstream_url) then
        clear_prefetched_session(false)
        return
    end
    if next_url == active_entry.upstream_url then
        clear_prefetched_session(false)
        return
    end
    if prefetched_matches_url(prefetched_session, next_url) then return end
    clear_prefetched_session(false)

    local next_proxy = active_entry.upstream_proxy
    if next_url:match("^https?://127%.0%.0%.1[:/]") or next_url:match("^https?://localhost[:/]") then
        next_proxy = "none"
    end

    local payload = {
        url = next_url,
        headers = active_entry.headers or {},
        thumb_policy = opts.thumb_policy,
    }
    if next_proxy ~= nil then
        payload.upstream_proxy = next_proxy
    end

    local body, err = utils.format_json(payload)
    if not body then
        msg.warn("failed to encode prefetch register payload: " .. tostring(err))
        return
    end

    prefetch_gen = prefetch_gen + 1
    local gen = prefetch_gen
    prefetch_register_url = next_url
    local expected_active = active_url

    run_curl_async({
        "--max-time", "3",
        "-X", "POST",
        "-H", "Content-Type: application/json",
        base_url .. "/api/register",
    }, body, {
        capture_stdout = true,
        capture_stderr = true,
    }, function(success, res)
        if gen == prefetch_gen then prefetch_register_url = nil end
        local parsed = success and parse_register_response(res)
        if not parsed then return end
        if gen ~= prefetch_gen or active_url ~= expected_active then
            unregister_session(parsed.sid, false)
            return
        end
        local pf_entry = {
            upstream_url = next_url,
            resolved_url = nil,
            main_url = parsed.main_url,
            thumb_url = parsed.thumb_url,
            sid = parsed.sid,
            thumb_policy = payload.thumb_policy,
            headers = payload.headers,
            upstream_proxy = payload.upstream_proxy,
            idle_extended = false,
        }
        prefetched_session = pf_entry
        local head_mb = tonumber(opts.prefetch_next_mb) or 16
        msg.info(string.format(
            "prefetched next episode registered (sid=%s, head=%dMiB, tail=2MiB)",
            tostring(parsed.sid), head_mb
        ))
        local pf_body = utils.format_json({
            head_mb = head_mb,
            tail_mb = 2,
        }) or "{}"
        run_curl_async({
            "--max-time", "3",
            "-w", "%{http_code}",
            "-X", "POST",
            "-H", "Content-Type: application/json",
            base_url .. "/api/session/" .. tostring(parsed.sid) .. "/prefetch",
        }, pf_body, { capture_stdout = true }, function(pf_ok, pf_res)
            if pf_ok and pf_res and pf_res.status == 0 and pf_res.stdout == "202" and prefetched_session == pf_entry then
                pf_entry.prefetch_accepted = true
                maybe_extend_prefetch_on_idle()
            end
        end)
    end)
end

schedule_prefetch_next = function(pending_url)
    clear_prefetch_timer()
    if not opts.enabled or not opts.prefetch_next or not active_url then
        return
    end
    prefetch_pending_url = pending_url
    local delay = tonumber(opts.prefetch_delay_secs) or 8
    if delay < 0 then
        delay = 0
    end
    prefetch_timer = mp.add_timeout(delay, function()
        prefetch_timer = nil
        prefetch_pending_url = nil
        start_prefetch_next()
    end)
end

local function reconcile_prefetch_with_playlist()
    if not opts.enabled or not opts.prefetch_next or not active_url then
        return
    end
    local active_entry = sessions_by_url[active_url]
    if not active_entry then
        return
    end
    local pos = mp.get_property_number("playlist-pos")
    local playlist = mp.get_property_native("playlist")
    if not pos or pos < 0 or type(playlist) ~= "table" then
        clear_prefetched_session(false)
        return
    end
    local next_item = playlist[pos + 2]
    local next_url = next_item and next_item.filename
    if not should_proxy_url(next_url) or next_url == active_entry.upstream_url
        or not is_prefetch_allowed_for_urls(next_url, active_entry.upstream_url) then
        clear_prefetched_session(false)
        return
    end
    if prefetched_matches_url(prefetched_session, next_url) or prefetch_register_url == next_url then
        clear_prefetch_timer()
        return
    end
    if prefetch_timer and prefetch_pending_url == next_url then
        return
    end
    clear_prefetched_session(false)
    schedule_prefetch_next(next_url)
end

local function schedule_playlist_reconcile()
    if not opts.enabled or not opts.prefetch_next or not active_url then
        return
    end
    clear_playlist_debounce_timer()
    playlist_debounce_timer = mp.add_timeout(0.15, function()
        playlist_debounce_timer = nil
        reconcile_prefetch_with_playlist()
    end)
end

local function adopt_prefetched_session(target)
    if not prefetched_matches_url(prefetched_session, target) then
        return false
    end
    local pf = prefetched_session
    local res = run_curl({ "--max-time", "0.25", "-w", "%{http_code}", "-X", "POST",
        base_url .. "/api/session/" .. tostring(pf.sid) .. "/heartbeat" })
    if not res or res.status ~= 0 or res.stdout ~= "204" then
        clear_prefetched_session(false)
        return false
    end
    if pf.thumb_policy ~= opts.thumb_policy then
        local body = utils.format_json({ thumb_policy = opts.thumb_policy })
        local res = body and run_curl({
            "--max-time", "0.6", "-w", "\n%{http_code}", "-X", "POST",
            "-H", "Content-Type: application/json", base_url .. "/api/session/" .. tostring(pf.sid) .. "/policy",
        }, body)
        if not res or res.status ~= 0 or not res.stdout or res.stdout:match("(%d%d%d)%s*$") ~= "200" then
            clear_prefetched_session(false)
            return false
        end
        pf.thumb_policy = opts.thumb_policy
    end
    prefetch_gen = prefetch_gen + 1
    prefetch_register_url = nil
    clear_prefetch_timer()
    clear_playlist_debounce_timer()
    prefetched_session = nil
    sessions_by_url[pf.main_url] = {
        sid = pf.sid,
        thumb_url = pf.thumb_url,
        thumb_policy = pf.thumb_policy,
        upstream_url = pf.upstream_url,
        headers = pf.headers,
        upstream_proxy = pf.upstream_proxy,
    }
    mp.set_property("stream-open-filename", pf.main_url)
    mp.set_property("file-local-options/ytdl", "no")
    mp.set_property("file-local-options/http-proxy", "")
    mp.set_property("file-local-options/prefetch-playlist", "no")
    apply_proxy_reconnect_opts()
    if opts.main_demuxer_max_bytes ~= "" then
        mp.set_property("file-local-options/demuxer-max-bytes", opts.main_demuxer_max_bytes)
    end
    if opts.main_demuxer_max_back_bytes ~= "" then
        mp.set_property("file-local-options/demuxer-max-back-bytes", opts.main_demuxer_max_back_bytes)
    end
    if active_url == nil then
        active_url = pf.main_url
        publish_session(sessions_by_url[pf.main_url])
        start_heartbeat()
    end
    msg.info(string.format("stream cached via prefetched session (sid=%s, policy=%s)", tostring(pf.sid), opts.thumb_policy))
    return true
end

-- Priority 5 runs BEFORE ytdl_hook (priority 10) for recovered handoff and prefetched episodes,
-- preventing yt-dlp.exe from spending ~2.5s probing extensionless 302 redirect URLs.
mp.add_hook("on_load", 5, function()
    if not opts.enabled then return end

    if recover_reload_handoff then
        local h = recover_reload_handoff
        recover_reload_handoff = nil
        local cur_pl_pos = mp.get_property_number("playlist-playing-pos", -1)
        local playlist_id = cur_pl_pos >= 0 and mp.get_property_number("playlist/" .. cur_pl_pos .. "/id")
        if (mp.get_time() - h.ts) <= 15 and playlist_id == h.playlist_id then
            mp.set_property("stream-open-filename", h.main_url)
            mp.set_property("file-local-options/ytdl", "no")
            mp.set_property("file-local-options/http-proxy", "")
            mp.set_property("file-local-options/prefetch-playlist", "no")
            apply_proxy_reconnect_opts()
            if opts.main_demuxer_max_bytes ~= "" then
                mp.set_property("file-local-options/demuxer-max-bytes", opts.main_demuxer_max_bytes)
            end
            if opts.main_demuxer_max_back_bytes ~= "" then
                mp.set_property("file-local-options/demuxer-max-back-bytes", opts.main_demuxer_max_back_bytes)
            end
            if h.pos and h.pos > 0.5 then
                mp.set_property("file-local-options/start", string.format("%.3f", h.pos))
            end
            pending_recover_resume = { main_url = h.main_url, pos = h.pos, pause = h.pause, ts = mp.get_time() }
            msg.info("reattached in-place reload to recovered stream-cache session")
            return
        end
        if active_url == h.main_url then release_url_session(h.main_url, false) end
    end

    if not prefetched_session then return end

    local target = mp.get_property("stream-open-filename")
    if not target or target == "" then
        target = mp.get_property("path")
    end
    if not should_proxy_url(target) then
        return
    end

    adopt_prefetched_session(target)
end)

-- Priority 60 runs after ytdl_hook (default 10), so resolved direct video URLs are supported too.
-- mpv's internal silent prefetch does not run the on_load hooks.
mp.add_hook("on_load", 60, function()
    if not opts.enabled then return end

    local target = mp.get_property("stream-open-filename")
    if not target or target == "" then
        target = mp.get_property("path")
    end
    if not should_proxy_url(target) then
        return
    end

    prefetch_gen = prefetch_gen + 1
    prefetch_register_url = nil
    clear_prefetch_timer()
    clear_playlist_debounce_timer()

    -- Fallback fast path in case ytdl_hook resolved the URL into a prefetched alias/resolved URL
    if adopt_prefetched_session(target) then
        return
    elseif prefetched_session then
        local old_sid = prefetched_session.sid
        prefetched_session = nil
        unregister_session(old_sid, false)
    end

    local upstream_proxy = mp.get_property("http-proxy") or ""
    -- Never route loopback upstream targets through an external HTTP proxy
    if target:match("^https?://127%.0%.0%.1[:/]") or target:match("^https?://localhost[:/]") then
        upstream_proxy = "none"
    elseif upstream_proxy == "" then
        upstream_proxy = nil -- Let Rust daemon auto-detect Windows system proxy
    end

    local payload = {
        url = target,
        headers = collect_headers(),
        thumb_policy = opts.thumb_policy,
    }
    if upstream_proxy ~= nil then
        payload.upstream_proxy = upstream_proxy
    end

    local body, err = utils.format_json(payload)
    if not body then
        msg.warn("failed to encode register payload: " .. tostring(err))
        return
    end

    if not ensure_proxy_running() then return end
    local res = run_curl({
        "--max-time", "0.6",
        "-X", "POST",
        "-H", "Content-Type: application/json",
        base_url .. "/api/register",
    }, body)
    local parsed = parse_register_response(res)
    if not parsed then
        msg.warn("invalid or unavailable register response from stream-cache daemon; opening upstream directly")
        return
    end

    sessions_by_url[parsed.main_url] = {
        sid = parsed.sid,
        thumb_url = parsed.thumb_url,
        thumb_policy = payload.thumb_policy,
        upstream_url = target,
        headers = payload.headers,
        upstream_proxy = payload.upstream_proxy,
    }
    mp.set_property("stream-open-filename", parsed.main_url)
    mp.set_property("file-local-options/http-proxy", "")
    -- Disable internal silent playlist prefetch on proxied streams so next episode
    -- always goes through `on_load` and gets registered with the local cache proxy.
    mp.set_property("file-local-options/prefetch-playlist", "no")
    apply_proxy_reconnect_opts()
    if opts.main_demuxer_max_bytes ~= "" then
        mp.set_property("file-local-options/demuxer-max-bytes", opts.main_demuxer_max_bytes)
    end
    if opts.main_demuxer_max_back_bytes ~= "" then
        mp.set_property("file-local-options/demuxer-max-back-bytes", opts.main_demuxer_max_back_bytes)
    end
    -- Only update active user-data immediately if no other file is currently playing
    if active_url == nil then
        active_url = parsed.main_url
        publish_session(sessions_by_url[parsed.main_url])
        start_heartbeat()
    end
    msg.info(string.format("stream cached via local proxy (sid=%s, policy=%s)", tostring(parsed.sid), opts.thumb_policy))
end)

-- Guard against async `set_proxy.lua` overwriting `http-proxy` after on_load
mp.observe_property("http-proxy", "string", function(_, val)
    if active_url and val and val ~= "" then
        mp.set_property("file-local-options/http-proxy", "")
    end
end)

mp.register_event("file-loaded", function()
    local open_fn = mp.get_property("stream-open-filename")
    local entry = open_fn and sessions_by_url[open_fn]
    if entry then
        if active_url and active_url ~= open_fn then
            release_url_session(active_url, false)
        end
        active_url = open_fn
        mp.set_property("file-local-options/http-proxy", "")
        publish_session(entry)
        start_heartbeat()
        schedule_prefetch_next()
        if pending_recover_resume then
            local pr = pending_recover_resume
            pending_recover_resume = nil
            if pr.main_url == open_fn and (mp.get_time() - pr.ts) < 15 then
                if pr.pos and pr.pos > 0.5 then
                    local cur_t = mp.get_property_number("time-pos", 0) or 0
                    if math.abs(cur_t - pr.pos) > 1.5 then
                        mp.commandv("seek", pr.pos, "absolute", "exact")
                    end
                end
                mp.set_property_bool("pause", pr.pause == true)
                mp.osd_message("缓存代理已自动恢复重连", 2)
            end
        end
    else
        clear_prefetched_session(false)
        if active_url then
            release_url_session(active_url, false)
        else
            stop_heartbeat()
            mp.set_property("user-data/stream-cache/thumb-url", "")
            mp.set_property("user-data/stream-cache/sid", "")
            mp.set_property("user-data/stream-cache/thumb-policy", "")
        end
    end
end)

mp.observe_property("playlist", "native", function()
    if active_url then
        schedule_playlist_reconcile()
    end
end)

mp.observe_property("playlist-pos", "number", function()
    if active_url then
        schedule_playlist_reconcile()
    end
end)

mp.observe_property("demuxer-cache-idle", "bool", function(_, is_idle)
    if is_idle then
        maybe_extend_prefetch_on_idle()
    end
end)

mp.observe_property("demuxer-cache-state", "native", function(_, cs)
    if not active_url or recover_in_flight or heartbeat_in_flight then
        return
    end
    if is_premature_eof(cs) then
        local now = mp.get_time()
        if (now - last_eof_probe_at) >= 3.0 then
            last_eof_probe_at = now
            send_heartbeat()
        end
    end
end)

mp.observe_property("idle-active", "bool", function(_, is_idle)
    if is_idle then
        clear_playlist_debounce_timer()
        clear_prefetched_session(false)
        if active_url then
            release_url_session(active_url, false)
        else
            stop_heartbeat()
        end
    end
end)

mp.register_event("end-file", function()
    if recover_reloading_url and active_url == recover_reloading_url then
        recover_reloading_url = nil
        return
    end
    recover_reloading_url = nil
    if active_url then
        release_url_session(active_url, false)
    end
end)

mp.register_event("shutdown", function()
    release_all_sessions(true)
end)

local function format_policy_label(policy)
    if policy == "on_demand" then
        return "智能按需模式 (on_demand)"
    end
    return "仅已缓存模式 (cache_only)"
end

local function show_stats()
    run_curl_async({ "--max-time", "1", base_url .. "/api/health" }, nil, {
        capture_stdout = true,
        capture_stderr = true,
    }, function(success, res)
        if not success or not res or res.status ~= 0 or not res.stdout or res.stdout == "" then
            msg.debug("osd: 共享缓存代理未运行")
            mp.osd_message("共享缓存代理未运行", 4)
            return
        end
        local data = utils.parse_json(res.stdout)
        if type(data) ~= "table" then
            msg.debug("osd: 共享缓存代理状态解析失败")
            mp.osd_message("共享缓存代理状态解析失败", 4)
            return
        end
        if not active_url then
            msg.debug("osd: 当前播放未经过共享缓存代理")
            mp.osd_message("当前播放未经过共享缓存代理", 4)
            return
        end
        local used_mb = (tonumber(data.cache_bytes) or 0) / (1024 * 1024)
        local max_mb = (tonumber(data.max_cache_bytes) or 0) / (1024 * 1024)
        local text = string.format(
            "共享缓存代理: %s | 策略: %s\n已缓存: %.1f / %.0f MiB (%d 分块)\n缩略图命中/未命中: %d / %d\non_demand 补拉/取消: %d / %d | 上游请求: %d",
            tostring(data.status or "ok"),
            format_policy_label(opts.thumb_policy),
            used_mb,
            max_mb,
            tonumber(data.cached_chunks) or 0,
            tonumber(data.thumb_hits) or 0,
            tonumber(data.thumb_misses) or 0,
            tonumber(data.thumb_on_demand_fetches) or 0,
            tonumber(data.thumb_on_demand_canceled) or 0,
            tonumber(data.upstream_requests) or 0
        )
        msg.debug("osd: " .. text)
        mp.osd_message(text, 4)
    end)
end

local policy_in_flight = false

local function sync_policy_to_session(sid, policy, on_done)
    local body, err = utils.format_json({ thumb_policy = policy })
    if not body then
        if on_done then on_done(false, nil, "json_encode:" .. tostring(err)) end
        return
    end
    run_curl_async({
        "--max-time", "2",
        "-w", "\n%{http_code}",
        "-X", "POST",
        "-H", "Content-Type: application/json",
        base_url .. "/api/session/" .. tostring(sid) .. "/policy",
    }, body, {
        capture_stdout = true,
        capture_stderr = true,
    }, function(success, res)
        local http_code = res and res.stdout and res.stdout:match("(%d%d%d)%s*$")
        local ok = success and res and res.status == 0 and http_code == "200"
        if on_done then
            on_done(ok, http_code, res and res.stderr or "", res and res.status)
        end
    end)
end

local function toggle_thumb_policy()
    if policy_in_flight or recover_in_flight then return end
    local prev_policy = opts.thumb_policy
    local next_policy = (prev_policy == "on_demand") and "cache_only" or "on_demand"
    local label = format_policy_label(next_policy)

    local entry = active_url and sessions_by_url[active_url]
    if not entry then
        opts.thumb_policy = next_policy
        mp.osd_message("缩略图策略已切换: " .. label .. "（将在下次网络播放生效）", 3)
        return
    end

    policy_in_flight = true

    local sid = entry.sid
    sync_policy_to_session(sid, next_policy, function(ok, http_code, stderr, status)
        policy_in_flight = false
        if not ok then
            msg.warn(string.format(
                "failed to sync thumb_policy=%s for sid=%s (status=%s, http=%s, stderr=%s)",
                next_policy,
                tostring(sid),
                tostring(status),
                tostring(http_code),
                tostring(stderr)
            ))
            mp.osd_message("缩略图策略同步代理失败: " .. format_policy_label(opts.thumb_policy), 3)
            return
        end
        if not active_url or sessions_by_url[active_url] ~= entry or entry.sid ~= sid then return end
        opts.thumb_policy = next_policy
        entry.thumb_policy = next_policy
        publish_session(entry)
        msg.info(string.format("updated thumb_policy=%s for sid=%s", next_policy, tostring(sid)))
        mp.osd_message("缩略图策略已切换: " .. label, 3)
    end)
end

mp.register_script_message("show-stats", show_stats)
mp.add_key_binding(nil, "show-stats", show_stats)
mp.register_script_message("toggle-thumb-policy", toggle_thumb_policy)
mp.add_key_binding(nil, "toggle-thumb-policy", toggle_thumb_policy)
