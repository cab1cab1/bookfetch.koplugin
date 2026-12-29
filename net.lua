local http = require("socket.http")
local https = require("ssl.https")
local ltn12 = require("ltn12")
local socket = require("socket")
local socketutil = require("socketutil")
local url_mod = require("socket.url")

local Net = {}
local CHUNK = 1024 * 1024

local function do_request(req_url, method, headers, source, sink, redirects)
    redirects = redirects or 0
    assert(redirects <= 5, "too many redirects")

    headers = headers or {}
    headers["User-Agent"] = headers["User-Agent"] or "Mozilla/5.0 (Android; KOReader)"

    local client = req_url:match("^https://") and https or http
    socketutil:set_timeout(30, 120)
    local ok, code, h = pcall(function()
        return socket.skip(1, client.request{
            url = req_url,
            method = method,
            headers = headers,
            source = source,
            sink = sink,
        })
    end)
    socketutil:reset_timeout()

    if not ok then return nil end

    -- Follow HTTP redirects (common on LibGen mirrors & Z-Library file links)
    if (code == 301 or code == 302 or code == 307 or code == 308) and h and h.location then
        local next_url = url_mod.absolute(req_url, h.location)
        local out = {}
        -- Re-create sink if it was a table sink
        return do_request(next_url, "GET", {
            ["User-Agent"] = headers["User-Agent"],
            ["Cookie"] = headers["Cookie"],
            ["Range"] = headers["Range"],
        }, nil, sink, redirects + 1)
    end

    return code, h
end

function Net.get(req_url, extra_headers)
    local out = {}
    local headers = {}
    for k, v in pairs(extra_headers or {}) do headers[k] = v end
    local code, h = do_request(req_url, "GET", headers, nil, ltn12.sink.table(out))
    assert(code == 200, "request failed (" .. tostring(code) .. ")")
    return table.concat(out), h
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
    local code, h = do_request(req_url, "POST", headers, ltn12.source.string(body), ltn12.sink.table(out))
    assert(code == 200, "POST failed (" .. tostring(code) .. ")")
    return table.concat(out), h
end

-- Downloads in 1 MB pieces, so progress can be shown and a stopped download resumes.
function Net.download(req_url, path, progress)
    local part = path .. ".part"
    local f = io.open(part, "ab")
    assert(f, "cannot write to the download folder")
    local have = f:seek("end")
    while true do
        local out = {}
        local code, h = do_request(req_url, "GET", { Range = "bytes=" .. have .. "-" .. (have + CHUNK - 1) },
            nil, ltn12.sink.table(out))
        local data = table.concat(out)
        if code == 200 then -- server ignores ranges: this is the whole file
            f:close()
            f = assert(io.open(part, "wb"))
            assert(f:write(data), "write failed (storage full?)")
            break
        end
        if code == 416 and have > 0 then break end -- already complete
        if code ~= 206 or #data == 0 then
            f:close()
            error("download failed (" .. tostring(code) .. ")", 0)
        end
        assert(f:write(data), "write failed (storage full?)")
        have = have + #data
        local total = tonumber(((h or {})["content-range"] or ""):match("/(%d+)"))
        if total and have >= total then break end
        if not total and #data < CHUNK then break end
        if not progress(have, total) then
            f:close()
            error("paused", 0)
        end
    end
    f:close()
    assert(os.rename(part, path))
end

function Net.downloadPagesAsCBZ(page_urls, dest_cbz, referer, progress)
    local total = #page_urls
    assert(total > 0, "Chapter has no pages")

    local tmp_dir = dest_cbz .. ".tmp"
    lfs.mkdir(tmp_dir)

    local headers = referer and { ["Referer"] = referer } or nil
    for i, img_url in ipairs(page_urls) do
        if progress and progress(i, total) == false then
            error("paused", 0)
        end
        local ext = img_url:match("%.(%a%a%a%a?)%??") or "jpg"
        local img_data = Net.get(img_url, headers)
        local img_path = string.format("%s/%03d.%s", tmp_dir, i, ext)
        local f = assert(io.open(img_path, "wb"))
        f:write(img_data)
        f:close()
    end

    local cmd = string.format('cd %q && zip -0 -q %q *', tmp_dir, dest_cbz)
    local ok = os.execute(cmd)
    os.execute(string.format('rm -rf %q', tmp_dir))
    assert(ok == 0 or ok == true, "Failed to create CBZ archive")
end


return Net

