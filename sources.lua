local json = require("json")
local url = require("socket.url")
local util = require("util")
local Net = require("net")

-- Each search returns { title, info, files = function() -> { {name, url, size} } }
local Sources = {}

local function safe(name)
    name = name:gsub("[/\\:*?\"<>|%c]", "_"):gsub("^%.+", "")
    local stem, ext = name:match("^(.*)(%.%w+)$")
    if not stem then stem, ext = name, "" end
    if #stem > 120 then stem = util.fixUtf8(stem:sub(1, 120), "") end
    return stem .. ext
end

local function str(v) return type(v) == "table" and table.concat(v, ", ") or tostring(v or "") end

function Sources.gutenberg(q)
    local res = json.decode(Net.get("https://gutendex.com/books/?copyright=false&search=" .. url.escape(q)))
    local out = {}
    for _, b in ipairs(res.results) do
        local link = b.formats["application/epub+zip"]
        if link then
            out[#out + 1] = { title = b.title,
                info = (b.authors[1] and b.authors[1].name or "") .. " · " .. b.download_count .. " downloads",
                files = function() return { { name = safe(b.title .. ".epub"), url = link } } end }
        end
    end
    return out
end

function Sources.archive(q)
    -- Only openly licensed or pre-1931 items.
    local query = "(" .. q:gsub("[^%w\128-\255 ]", " ") .. ") AND mediatype:texts"
        .. " AND (licenseurl:*creativecommons* OR date:[0001-01-01 TO 1930-12-31]) AND NOT access-restricted-item:true"
    local res = json.decode(Net.get("https://archive.org/advancedsearch.php?output=json&rows=30&fl[]=identifier"
        .. "&fl[]=title&fl[]=downloads&fl[]=item_size&q=" .. url.escape(query)))
    local out = {}
    for _, d in ipairs(res.response.docs) do
        out[#out + 1] = { title = str(d.title),
            info = util.getFriendlySize(tonumber(d.item_size) or 0) .. " · " .. tostring(d.downloads or 0) .. " downloads",
            files = function()
                local meta = json.decode(Net.get("https://archive.org/metadata/" .. url.escape(d.identifier)))
                local files = {}
                for _, f in ipairs(meta.files or {}) do
                    local ext = f.name:lower():match("%.(%w+)$")
                    if f.private ~= "true" and ({ epub = 1, pdf = 1, cbz = 1, cbr = 1 })[ext or ""] then
                        local path = f.name:gsub("[^/]+", url.escape)
                        files[#files + 1] = { name = safe(f.name), size = tonumber(f.size),
                            url = "https://archive.org/download/" .. url.escape(d.identifier) .. "/" .. path }
                    end
                end
                table.sort(files, function(a, b) return a.name < b.name end)
                return files
            end }
    end
    return out
end

function Sources.arxiv(q)
    local xml = Net.get("https://export.arxiv.org/api/query?max_results=30&search_query=all:" .. url.escape(q))
    local out = {}
    for entry in xml:gmatch("<entry>(.-)</entry>") do
        local id = entry:match("<id>%s*https?://arxiv%.org/abs/([^<%s]+)")
        local title = util.htmlEntitiesToUtf8((entry:match("<title>(.-)</title>") or ""):gsub("%s+", " "))
        if id then
            out[#out + 1] = { title = title, info = id .. " · " .. (entry:match("<published>(%d+)") or ""),
                files = function()
                    return { { name = safe(title .. ".pdf"), url = "https://arxiv.org/pdf/" .. id } }
                end }
        end
    end
    return out
end

-- ============================================================================
-- LIBRARY GENESIS
-- ============================================================================
local LIBGEN_MIRRORS = { "https://libgen.is", "https://libgen.rs", "https://libgen.st" }
local LIBGEN_DL_MIRRORS = { "http://library.lol", "https://libgen.li" }

function Sources.libgen(q)
    local custom = G_reader_settings:readSetting("bookfetch_libgen_mirror")
    local mirrors = {}
    if custom and custom ~= "" then mirrors[#mirrors + 1] = custom:gsub("/+$", "") end
    for _, m in ipairs(LIBGEN_MIRRORS) do mirrors[#mirrors + 1] = m end

    local html, active_mirror
    for _, m in ipairs(mirrors) do
        local ok, res = pcall(Net.get, m .. "/search.php?req=" .. url.escape(q) .. "&res=25&view=simple")
        if ok and res and res:find("<table") then
            html, active_mirror = res, m
            break
        end
    end
    assert(html, "Could not reach any Library Genesis mirror.")

    local ids = {}
    for id in html:gmatch("<tr[^>]*>%s*<td>(%d+)</td>") do
        ids[#ids + 1] = id
    end
    if #ids == 0 then return {} end

    local fields = "id,title,author,year,extension,filesize,md5"
    local meta_raw = Net.get(active_mirror .. "/json.php?ids=" .. table.concat(ids, ",") .. "&fields=" .. fields)
    local books = json.decode(meta_raw) or {}

    local out = {}
    for _, b in ipairs(books) do
        local title = util.htmlEntitiesToUtf8(str(b.title))
        local author = util.htmlEntitiesToUtf8(str(b.author))
        local ext = str(b.extension):lower()
        local size = tonumber(b.filesize)
        local md5 = str(b.md5)

        if md5 ~= "" and ext ~= "" then
            out[#out + 1] = {
                title = title,
                info = string.format("%s · %s · %s",
                    author ~= "" and author or "Unknown",
                    ext:upper(),
                    size and util.getFriendlySize(size) or "?"),
                files = function()
                    local dl_url
                    for _, dl_base in ipairs(LIBGEN_DL_MIRRORS) do
                        local target = dl_base:find("=") and (dl_base .. md5) or (dl_base .. "/" .. md5)
                        local ok, page = pcall(Net.get, target)
                        if ok and page then
                            local link = page:match('<a[^>]+href="([^"]+)"[^>]*>GET</a>')
                                or page:match('<a[^>]+href="([^"]+get%.php[^"]+)"')
                            if link then
                                dl_url = url.absolute(target, util.htmlEntitiesToUtf8(link))
                                break
                            end
                        end
                    end
                    assert(dl_url, "Could not resolve LibGen direct download link.")
                    return { {
                        name = safe(title .. "." .. ext),
                        size = size,
                        url = dl_url,
                    } }
                end
            }
        end
    end
    return out
end

-- ============================================================================
-- Z-LIBRARY (EAPI)
-- ============================================================================
local function zlib_domain()
    local d = G_reader_settings:readSetting("bookfetch_zlib_domain") or "https://z-library.sk"
    if not d:match("^https?://") then d = "https://" .. d end
    return d:gsub("/+$", "")
end

local function zlib_headers()
    local uid = G_reader_settings:readSetting("bookfetch_zlib_userid")
    local ukey = G_reader_settings:readSetting("bookfetch_zlib_userkey")
    assert(uid and ukey and uid ~= "" and ukey ~= "",
        "Z-Library login required. Open BookFetch → Settings to log in.")
    return {
        ["remix-userid"] = tostring(uid),
        ["remix-userkey"] = tostring(ukey),
        ["Cookie"] = string.format("remix_userid=%s; remix_userkey=%s", tostring(uid), tostring(ukey)),
    }
end

function Sources.zlibraryLogin(domain, email, password)
    if not domain:match("^https?://") then domain = "https://" .. domain end
    domain = domain:gsub("/+$", "")

    local raw = Net.postForm(domain .. "/eapi/user/login", {
        email = email,
        password = password,
    })
    local res = json.decode(raw)
    if res and res.success == 1 and res.user then
        G_reader_settings:saveSetting("bookfetch_zlib_domain", domain)
        G_reader_settings:saveSetting("bookfetch_zlib_userid", tostring(res.user.id))
        G_reader_settings:saveSetting("bookfetch_zlib_userkey", tostring(res.user.remix_userkey))
        G_reader_settings:flush()
        return true
    end
    return false, (res and res.error) or "Invalid credentials or domain"
end

function Sources.zlibrary(q)
    local domain = zlib_domain()
    local headers = zlib_headers()

    local raw = Net.postForm(domain .. "/eapi/book/search", {
        message = q,
        page = 1,
        limit = 25,
    }, headers)

    local res = json.decode(raw)
    assert(res and res.success == 1, (res and res.error) or "Z-Library search failed.")

    local out = {}
    for _, b in ipairs(res.books or {}) do
        local title = util.htmlEntitiesToUtf8(str(b.title))
        local author = util.htmlEntitiesToUtf8(str(b.author))
        local ext = str(b.extension):lower()
        local size_str = str(b.filesizeString)
        local book_id = tostring(b.id)
        local book_hash = tostring(b.hash)

        out[#out + 1] = {
            title = title,
            info = string.format("%s · %s · %s",
                author ~= "" and author or "Unknown",
                ext:upper(),
                size_str ~= "" and size_str or "?"),
            files = function()
                local dl_raw = Net.get(string.format("%s/eapi/book/%s/%s/file", domain, book_id, book_hash), headers)
                local dl_res = json.decode(dl_raw)
                assert(dl_res and dl_res.success == 1 and dl_res.file and dl_res.file.downloadLink,
                    (dl_res and dl_res.error) or "Daily download limit reached or file unavailable.")
                return { {
                    name = safe(title .. "." .. ext),
                    size = tonumber(b.filesize),
                    url = dl_res.file.downloadLink,
                } }
            end
        }
    end
    return out
end

return Sources
