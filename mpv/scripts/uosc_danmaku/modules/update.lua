local msg = require('mp.msg')
local utils = require("mp.utils")

local repo = "Tony15246/uosc_danmaku"

local local_version = VERSION or "0.0.0"

local function version_greater(v1, v2)
    local function parse(ver)
        local a, b, c = ver:match("v?(%d+)%.(%d+)%.(%d+)")
        return tonumber(a), tonumber(b), tonumber(c)
    end
    local a1, a2, a3 = parse(v1)
    local b1, b2, b3 = parse(v2)
    if a1 ~= b1 then return a1 > b1 end
    if a2 ~= b2 then return a2 > b2 end
    return a3 > b3
end

local function get_latest_release(repo)
    local url = "https://api.github.com/repos/" .. repo .. "/releases/latest"
    local cmd = { "curl", "-sL", url }
    local res = mp.command_native({
        name = "subprocess",
        args = cmd,
        capture_stdout = true,
        capture_stderr = true,
        playback_only = false,
    })
    if not res or res.status ~= 0 then return nil end
    local tag = res.stdout:match([["tag_name"%s*:%s*"([^"]+)"]])
    local zip_url = res.stdout:match([["browser_download_url"%s*:%s*"([^"]+%.zip)"]])
    return tag, zip_url
end

function check_for_update()
    local latest_version, download_url = get_latest_release(repo)
    if not latest_version or not download_url then
        show_message("❌ 无法获取最新版本信息")
        msg.warn("❌ 无法获取最新版本信息")
        return
    end

    if not version_greater(latest_version, local_version) then
        show_message("✅ 已是最新版本 ("..local_version..")")
        msg.info("✅ 已是最新版本")
        return
    end

    local release_page = "https://github.com/" .. repo .. "/releases/tag/" .. latest_version
    show_message("上游新版本: " .. latest_version .. "。本地定制版不会自动覆盖。", 5)
    msg.info("上游新版本: " .. release_page)
end
