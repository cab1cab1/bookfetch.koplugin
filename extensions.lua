local DataStorage = require("datastorage")
local json = require("json")
local lfs = require("libs/libkoreader-lfs")
local url = require("socket.url")
local util = require("util")
local Net = require("net")

local DEFAULT_REPO_URL = "https://raw.githubusercontent.com/cab1cab1/bookfetch-extensions/main/index.json"

local Extensions = {
    loaded = {},
}

local function valid_id(id)
    return type(id) == "string"
        and id:match("^[%w_%-%.]+$")
        and not id:match("^%.")
        and not id:match("%.%.")
end

function Extensions.dir()
    local base = (G_reader_settings:readSetting("home_dir") or DataStorage:getFullDataDir()) .. "/BookFetch"
    lfs.mkdir(base)
    local ext_dir = base .. "/extensions"
    lfs.mkdir(ext_dir)
    return ext_dir
end

local function make_env()
    -- Deliberately do not fall back to _G: downloaded extensions receive only
    -- the APIs they need, not the entire KOReader process environment.
    return {
        Net = Net,
        json = json,
        url = url,
        util = util,
        string = string,
        table = table,
        math = math,
        ipairs = ipairs,
        pairs = pairs,
        tonumber = tonumber,
        tostring = tostring,
        type = type,
        select = select,
        next = next,
        error = error,
        assert = assert,
        pcall = pcall,
        xpcall = xpcall,
    }
end

local function valid_extension(ext)
    return type(ext) == "table"
        and valid_id(ext.id)
        and type(ext.name) == "string"
        and ext.name ~= ""
        and type(ext.search) == "function"
        and type(ext.chapters) == "function"
        and type(ext.pages) == "function"
        and (ext.type == nil or ext.type == "manga" or ext.type == "book")
end

function Extensions.reload()
    Extensions.loaded = {}
    local dir = Extensions.dir()

    for file in lfs.dir(dir) do
        if file:match("^[%w_%-%.]+%.lua$") then
            local chunk = loadfile(dir .. "/" .. file)
            if chunk then
                setfenv(chunk, make_env())
                local ok, ext = pcall(chunk)
                if ok and valid_extension(ext) then
                    ext._filename = file
                    Extensions.loaded[#Extensions.loaded + 1] = ext
                end
            end
        end
    end

    table.sort(Extensions.loaded, function(a, b) return a.name < b.name end)
    return Extensions.loaded
end

function Extensions.fetchRepo()
    local repo_url = G_reader_settings:readSetting("bookfetch_ext_repo")
    if not repo_url or repo_url == "" then
        repo_url = DEFAULT_REPO_URL
    end

    local raw = Net.get(repo_url)
    local list = json.decode(raw)
    assert(type(list) == "table", "Invalid index.json format")

    for i, item in ipairs(list) do
        assert(type(item) == "table"
            and valid_id(item.id)
            and type(item.name) == "string"
            and type(item.url) == "string"
            and item.url:match("^https://"),
            "Invalid extension entry at index " .. tostring(i))
    end

    return list
end

function Extensions.install(item)
    assert(type(item) == "table" and valid_id(item.id), "Invalid extension ID")
    assert(type(item.url) == "string" and item.url:match("^https://"), "Extension URL must use HTTPS")

    local code = Net.get(item.url)
    assert(type(code) == "string" and #code > 20, "Downloaded extension file is empty")
    assert(#code <= 512 * 1024, "Extension file is unexpectedly large")

    local path = Extensions.dir() .. "/" .. item.id .. ".lua"
    local temporary_path = path .. ".tmp"
    local f = assert(io.open(temporary_path, "wb"))
    local wrote, write_err = f:write(code)
    f:close()
    if not wrote then
        os.remove(temporary_path)
        error(write_err or "Could not write extension file")
    end

    local renamed, rename_err = os.rename(temporary_path, path)
    if not renamed then
        os.remove(temporary_path)
        error(rename_err or "Could not install extension file")
    end

    Extensions.reload()
    for _, ext in ipairs(Extensions.loaded) do
        if ext.id == item.id then return true end
    end
    os.remove(path)
    Extensions.reload()
    error("Downloaded extension did not pass validation")
end

function Extensions.uninstall(id)
    assert(valid_id(id), "Invalid extension ID")
    local path = Extensions.dir() .. "/" .. id .. ".lua"
    os.remove(path)
    Extensions.reload()
end

return Extensions
