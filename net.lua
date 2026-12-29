local http = require("socket.http")
local https = require("ssl.https")
local ltn12 = require("ltn12")
local socket = require("socket")
local socketutil = require("socketutil")
local url_mod = require("socket.url")
local lfs = require("libs/libkoreader-lfs")

local Net = {}
local CHUNK = 1024 * 1024

local function host_of(value)
    return (value or ""):match("^https?://([^/%?#]+)")
end

local function copy_redirect_headers(headers, from_url, to_url)
    local out = {}
    local same_host = host_of(from_url) == host_of(to_url)
    for key, value in pairs(headers or {}) do
        local lower = key:lower()
        if lower ~= "host"
            and lower ~= "content-length"
            and lower ~= "content-type"
            and (same_host or (lower ~= "cookie" and lower ~= "authorization"))
        then
            out[key] = value
        end
    end
    return out
end

local function do_request(req_url, method, headers, source, sink_table, redirects)
    redirects = redirects or 0
    assert(redirects <= 5, "too many redirects")

    headers = headers or {}
    headers["User-Agent"] = headers["User-Agent"] or "Mozilla/5.0 (Android; KOReader)"

    local client = req_url:match("^https://") and https or http
    socketutil:set_timeout(30, 120)
    local ok, code, response_headers = pcall(function()
        return socket.skip(1, client.request{
            url = req_url,
            method = method,
            headers = headers,
            source = source,
            sink = ltn12.sink.table(sink_table),
        })
    end)
    socketutil:reset_timeout()

    if not ok then return nil end

    if (code == 301 or code == 302 or code == 303 or code == 307 or code == 308)
        and response_headers and response_headers.location
    then
        local next_url = url_mod.absolute(req_url, response_headers.location)
        local next_headers = copy_redirect_headers(headers, req_url, next_url)
        -- Drop any body returned with the redirect before collecting the final response.
        for i = #sink_table, 1, -1 do sink_table[i] = nil end
        -- POST redirects are followed as GET, matching common 301/302/303 behavior.
        return do_request(next_url, "GET", next_headers, nil, sink_table, redirects + 1)
    end

    return code, response_headers
end

function Net.get(req_url, extra_headers)
    local out = {}
    local headers = {}
    for k, v in pairs(extra_headers or {}) do headers[k] = v end
    local code, response_headers = do_request(req_url, "GET", headers, nil, out)
    assert(code == 200, "request failed (" .. tostring(code) .. ")")
    return table.concat(out), response_headers
end

function Net.postForm(req_url, params, extra_headers)
    local parts = {}
    for k, v in pairs(params or {}) do
        if type(v) == "table" then
            for _, item in ipairs(v) do
                parts[#parts + 1] = url_mod.escape(k) .. "[]=" .. url_mod.escape(tostring(item))
            end
        else
            parts[#parts + 1] = url_mod.escape(k) .. "=" .. url_mod.escape(tostring(v))
        end
    end
    local body = table.concat(parts, "&")

    local headers = {
        ["Content-Type"] = "application/x-www-form-urlencoded",
        ["Content-Length"] = tostring(#body),
        ["Accept"] = "application/json",
    }
    for k, v in pairs(extra_headers or {}) do headers[k] = v end

    local out = {}
    local code, response_headers = do_request(
        req_url, "POST", headers, ltn12.source.string(body), out
    )
    assert(code == 200, "POST failed (" .. tostring(code) .. ")")
    return table.concat(out), response_headers
end

function Net.download(req_url, path, progress)
    local part = path .. ".part"
    local f = io.open(part, "ab")
    assert(f, "cannot write to the download folder")
    local have = f:seek("end")

    while true do
        local out = {}
        local code, response_headers = do_request(
            req_url,
            "GET",
            { Range = "bytes=" .. have .. "-" .. (have + CHUNK - 1) },
            nil,
            out
        )
        local data = table.concat(out)

        if code == 200 then
            f:close()
            f = assert(io.open(part, "wb"))
            assert(f:write(data), "write failed (storage full?)")
            break
        end
        if code == 416 and have > 0 then break end
        if code ~= 206 or #data == 0 then
            f:close()
            error("download failed (" .. tostring(code) .. ")", 0)
        end

        assert(f:write(data), "write failed (storage full?)")
        have = have + #data
        local total = tonumber(((response_headers or {})["content-range"] or ""):match("/(%d+)"))
        if total and have >= total then break end
        if not total and #data < CHUNK then break end
        if progress and progress(have, total) == false then
            f:close()
            error("paused", 0)
        end
    end

    f:close()
    assert(os.rename(part, path))
end

local function remove_tree(path)
    local attr = lfs.attributes(path)
    if not attr then return end
    if attr.mode == "directory" then
        for name in lfs.dir(path) do
            if name ~= "." and name ~= ".." then
                remove_tree(path .. "/" .. name)
            end
        end
        lfs.rmdir(path)
    else
        os.remove(path)
    end
end

local function shell_quote(value)
    return "'" .. tostring(value):gsub("'", "'\\''") .. "'"
end

local function command_succeeded(a, b, c)
    if a == true then return true end
    if type(a) == "number" then return a == 0 end
    return c == 0
end

function Net.downloadPagesAsCBZ(page_urls, dest_cbz, referer, progress)
    assert(type(page_urls) == "table" and #page_urls > 0, "Chapter has no pages")

    local tmp_dir = dest_cbz .. ".tmp"
    remove_tree(tmp_dir)
    assert(lfs.mkdir(tmp_dir), "Could not create temporary chapter folder")

    local ok, err = pcall(function()
        local headers = referer and { ["Referer"] = referer } or nil

        for i, img_url in ipairs(page_urls) do
            if progress and progress(i, #page_urls) == false then
                error("paused", 0)
            end

            assert(type(img_url) == "string" and img_url:match("^https?://"),
                "Invalid page URL at index " .. tostring(i))

            local ext = img_url:match("%.(%a%a%a%a?)%??") or "jpg"
            ext = ext:lower()
            if ext ~= "jpg" and ext ~= "jpeg" and ext ~= "png" and ext ~= "webp" and ext ~= "gif" then
                ext = "jpg"
            end

            local img_data = Net.get(img_url, headers)
            local img_path = string.format("%s/%03d.%s", tmp_dir, i, ext)
            local f = assert(io.open(img_path, "wb"))
            assert(f:write(img_data), "Could not write page " .. tostring(i))
            f:close()
        end

        local command = "cd " .. shell_quote(tmp_dir)
            .. " && zip -0 -q " .. shell_quote(dest_cbz) .. " *"
        local a, b, c = os.execute(command)
        assert(command_succeeded(a, b, c), "Failed to create CBZ archive")
    end)

    remove_tree(tmp_dir)
    if not ok then
        os.remove(dest_cbz)
        error(err, 0)
    end
end

return Net
