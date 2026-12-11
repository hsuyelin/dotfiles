-- Adopt the macOS manual HTTP(S) proxy without overriding explicit mpv or
-- environment configuration. PAC, automatic discovery, and SOCKS aren't HTTP proxies.
local applied, raw_applied
local function update_proxy()
    if mp.get_property('platform') ~= 'darwin' then return end
    local result = mp.command_native({name = 'subprocess', capture_stdout = true, playback_only = false,
        args = {'/usr/sbin/scutil', '--proxy'}})
    if not result or result.status ~= 0 then return end
    local settings = {}
    for line in result.stdout:gmatch('[^\n]+') do
        local key, val = line:match('^  ([%a]+)%s*:%s*(.-)%s*$')
        if key then settings[key] = val end
    end
    local function url(prefix)
        if settings[prefix .. 'Enable'] ~= '1' then return end
        local host, port = settings[prefix .. 'Proxy'], tonumber(settings[prefix .. 'Port'])
        if not host or not port or port < 1 or port > 65535 or port % 1 ~= 0 then return end
        if host:find(':', 1, true) then
            if not (host:match('^[%x:]+$') or host:match('^%[[%x:]+%]$')) then return end
            if host:sub(1, 1) ~= '[' then host = '[' .. host .. ']' end
        elseif not host:match('^[%w_.%-]+$') then return end
        return ('http://%s:%d'):format(host, port)
    end
    local target = mp.get_property('stream-open-filename') or mp.get_property('path') or ''
    local scheme, authority = target:match('^(https?)://([^/?#]+)')
    local host = authority and authority:gsub('^.*@', ''):match('^(%b[])')
        or authority and authority:gsub('^.*@', ''):match('^([^:]+)')
    local proxy = scheme and ((scheme == 'https' and url('HTTPS')) or url('HTTP'))
    if host then
        host = host:lower()
        if host == 'localhost' or host == '[::1]' or host:match('^127%.') then proxy = nil end
        local exceptions = false
        for line in result.stdout:gmatch('[^\n]+') do
            if line:match('^  ExceptionsList%s*:') then exceptions = true
            elseif exceptions then
                local domain = line:match('^    %d+%s*:%s*(.-)%s*$')
                if not domain then break end
                domain = domain:lower()
                if host == domain or (domain:sub(1, 2) == '*.' and host:sub(-#domain + 1) == domain:sub(2)) then proxy = nil; break end
            end
        end
        if settings.ExcludeSimpleHostnames == '1' and not host:find('%.') then proxy = nil end
    end
    local http_env = os.getenv('http_proxy') or os.getenv('HTTP_PROXY')
    local https_env = os.getenv('https_proxy') or os.getenv('HTTPS_PROXY')
    local all_env = os.getenv('all_proxy') or os.getenv('ALL_PROXY')
    if (http_env and http_env ~= '') or (https_env and https_env ~= '') or (all_env and all_env ~= '') then proxy = nil end
    local current = mp.get_property('http-proxy', '')
    if (current == '' or current == applied) and current ~= (proxy or '') then
        applied = proxy
        mp.set_property('http-proxy', proxy or '')
    end
    local raw = mp.get_property_native('options/ytdl-raw-options', {})
    if raw.proxy == nil or raw.proxy == raw_applied then
        raw_applied = proxy
        if raw.proxy ~= proxy then raw.proxy = proxy; mp.set_property_native('options/ytdl-raw-options', raw) end
    end
end
mp.add_hook('on_load', 4, update_proxy)
mp.register_script_message('refresh-proxy', update_proxy)
