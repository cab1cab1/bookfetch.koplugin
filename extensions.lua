local DataStorage = require("datastorage")
local json = require("json")
local lfs = require("libs/libkoreader-lfs")
local url = require("socket.url")
local util = require("util")
local Net = require("net")

local Extensions = {
    loaded = {},
}

function Extensions.dir()
    local base = (G_reader_settings:readSetting("home_dir") or DataStorage:getFullDataDir()) .. "/BookFetch"
    lfs.mkdir(base)
    local ext_dir = base .. "/extensions"
    lfs.mkdir(ext_dir)
    return ext_dir
end

local function make_env()
    return setmetatable({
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
    }, { __index = _G })
end

function Extensions.reload()
    Extensions.loaded = {}
    local dir = Extensions.dir()
    for file in lfs.dir(dir) do
        if file:match("%.lua$") then
            local chunk = loadfile(dir .. "/" .. file)
            if chunk then
                setfenv(chunk, make_env())
                local ok, ext = pcall(chunk)
                if ok and type(ext) == "table" and ext.id and ext.name and ext.search then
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
    local repo_url = G_reader_settings:readSetting("bookfetch_ext_repo") or ""
    assert(repo_url ~= "", "No extension repository URL set. Open BookFetch → Settings → Extension repo URL.")
    local raw = Net.get(repo_url)
    local list = json.decode(raw)
    assert(type(list) == "table", "Invalid index.json format")
    return list
end

function Extensions.install(item)
    assert(item.id and item.url, "Invalid extension entry")
    local code = Net.get(item.url)
    assert(code and #code > 20, "Downloaded extension file is empty")
    local path = Extensions.dir() .. "/" .. item.id:gsub("[^%w_%-%.]", "_") .. ".lua"
    local f = assert(io.open(path, "wb"))
    f:write(code)
    f:close()
    Extensions.reload()
end

function Extensions.uninstall(id)
    local path = Extensions.dir() .. "/" .. id:gsub("[^%w_%-%.]", "_") .. ".lua"
    os.remove(path)
    Extensions.reload()
end

return Extensions
