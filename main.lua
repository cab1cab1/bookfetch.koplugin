local DataStorage = require("datastorage")
local Device = require("device")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local MultiInputDialog = require("ui/widget/multiinputdialog")
local Menu = require("ui/widget/menu")
local NetworkMgr = require("ui/network/manager")
local Trapper = require("ui/trapper")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local lfs = require("libs/libkoreader-lfs")
local util = require("util")
local _ = require("gettext")
local Net = require("net")
local Sources = require("sources")
local Extensions = require("extensions")

local Plugin = WidgetContainer:extend({
    name = "bookfetch",
})

local function message(text)
    UIManager:show(InfoMessage:new({
        text = text,
    }))
end

local function queue()
    return G_reader_settings:readSetting("bookfetch_queue") or {}
end

local function save(q)
    G_reader_settings:saveSetting("bookfetch_queue", q)
    G_reader_settings:flush()
end

local function safe_name(name)
    return name:gsub("[/\\:*?\"<>|%c]", "_"):gsub("^%.+", "")
end

local function folder(subfolder)
    local dir = (G_reader_settings:readSetting("home_dir")
        or DataStorage:getFullDataDir()) .. "/BookFetch"

    lfs.mkdir(dir)

    if subfolder and subfolder ~= "" then
        dir = dir .. "/" .. safe_name(subfolder)
        lfs.mkdir(dir)
    end

    return dir
end

local function list(title, items)
    local menu = Menu:new({
        title = title,
        item_table = items,
        is_popout = false,
        is_borderless = true,
        width = Device.screen:getWidth(),
        height = Device.screen:getHeight(),
        multilines_show_more_text = true,
    })

    UIManager:show(menu)
    return menu
end

local function online(task)
    NetworkMgr:runWhenOnline(function()
        Trapper:wrap(function()
            local ok, err = pcall(task)
            Trapper:clear()

            if not ok then
                message("BookFetch: " .. tostring(err))
            end
        end)
    end)
end

function Plugin:pickFiles(title, files)
    local chosen = {}
    local menu

    local function items()
        local result = {
            {
                text = _("▶ Add ticked files to the queue"),
                bold = true,
                callback = function()
                    local q = queue()
                    local seen = {}
                    local added = 0

                    for _, file in ipairs(q) do
                        seen[file.url] = true
                    end

                    for i, file in ipairs(files) do
                        if chosen[i] and not seen[file.url] then
                            q[#q + 1] = file
                            seen[file.url] = true
                            added = added + 1
                        end
                    end

                    save(q)
                    UIManager:close(menu)
                    message(
                        added
                            .. " file(s) added. Start them from BookFetch → Download queue."
                    )
                end,
            },
        }

        for i, file in ipairs(files) do
            result[#result + 1] = {
                text = (chosen[i] and "☑ " or "☐ ") .. file.name,
                mandatory = file.size and util.getFriendlySize(file.size) or "?",
                callback = function()
                    chosen[i] = not chosen[i]
                    menu:switchItemTable(title, items(), -1)
                end,
            }
        end

        return result
    end

    if #files == 1 then
        chosen[1] = true
    end

    menu = list(title, items())
end

function Plugin:search(source, label)
    local dialog

    dialog = InputDialog:new({
        title = label,
        buttons = {
            {
                {
                    text = _("Cancel"),
                    id = "close",
                    callback = function()
                        UIManager:close(dialog)
                    end,
                },
                {
                    text = _("Search"),
                    is_enter_default = true,
                    callback = function()
                        local query = dialog:getInputText()
                        UIManager:close(dialog)

                        if query == "" then
                            return
                        end

                        online(function()
                            Trapper:info("Searching…")
                            local items = {}

                            for _, result in ipairs(Sources[source](query)) do
                                items[#items + 1] = {
                                    text = result.title .. "\n" .. result.info,
                                    callback = function()
                                        online(function()
                                            Trapper:info("Getting file list…")
                                            local files = result.files()

                                            if #files == 0 then
                                                return message(
                                                    "No downloadable books in this item."
                                                )
                                            end

                                            self:pickFiles(result.title, files)
                                        end)
                                    end,
                                }
                            end

                            if #items == 0 then
                                return message("Nothing found.")
                            end

                            list(label, items)
                        end)
                    end,
                },
            },
        },
    })

    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function Plugin:searchExtension(ext)
    local dialog

    dialog = InputDialog:new({
        title = ext.name,
        buttons = {
            {
                {
                    text = _("Cancel"),
                    id = "close",
                    callback = function()
                        UIManager:close(dialog)
                    end,
                },
                {
                    text = _("Search"),
                    is_enter_default = true,
                    callback = function()
                        local query = dialog:getInputText()
                        UIManager:close(dialog)

                        if query == "" then
                            return
                        end

                        online(function()
                            Trapper:info("Searching " .. ext.name .. "…")
                            local items = {}

                            for _, result in ipairs(ext.search(query)) do
                                items[#items + 1] = {
                                    text = result.title .. "\n" .. (result.info or ""),
                                    callback = function()
                                        online(function()
                                            Trapper:info("Fetching chapter/file list…")
                                            local raw_files = ext.chapters(result)

                                            if #raw_files == 0 then
                                                return message("Nothing found.")
                                            end

                                            local files = {}

                                            for _, file in ipairs(raw_files) do
                                                files[#files + 1] = {
                                                    name = safe_name(file.name),
                                                    size = file.size,
                                                    url = file.url
                                                        or (ext.id .. "://" .. tostring(file.id)),
                                                    subfolder = ext.type == "manga"
                                                        and result.title
                                                        or nil,
                                                    ext_id = ext.id,
                                                    chapter_data = file,
                                                    is_manga = ext.type == "manga",
                                                }
                                            end

                                            self:pickFiles(result.title, files)
                                        end)
                                    end,
                                }
                            end

                            if #items == 0 then
                                return message("Nothing found.")
                            end

                            list(ext.name, items)
                        end)
                    end,
                },
            },
        },
    })

    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function Plugin:showExtensionManager()
    online(function()
        Trapper:info("Fetching extension repository…")

        local repo = Extensions.fetchRepo()
        local installed = {}

        for _, extension in ipairs(Extensions.loaded) do
            installed[extension.id] = extension.version or "installed"
        end

        local items = {}

        for _, item in ipairs(repo) do
            local installed_version = installed[item.id]
            local status

            if installed_version
                and item.version
                and tostring(installed_version) ~= tostring(item.version)
            then
                status = string.format(
                    "↑ Update available (v%s → v%s)",
                    tostring(installed_version),
                    tostring(item.version)
                )
            elseif installed_version then
                status = string.format(
                    "✓ Installed (v%s) · Tap to uninstall",
                    tostring(installed_version)
                )
            else
                status = string.format(
                    "v%s · Tap to install",
                    tostring(item.version or "1")
                )
            end

            items[#items + 1] = {
                text = string.format(
                    "%s [%s]\n%s",
                    item.name,
                    item.lang or "multi",
                    status
                ),
                callback = function()
                    online(function()
                        if installed_version
                            and tostring(installed_version) == tostring(item.version)
                        then
                            Extensions.uninstall(item.id)
                            message(
                                "Uninstalled " .. item.name .. ". Reopen BookFetch menu."
                            )
                        else
                            Trapper:info("Installing " .. item.name .. "…")
                            Extensions.install(item)
                            message(
                                "Installed " .. item.name .. "! Reopen BookFetch menu."
                            )
                        end
                    end)
                end,
            }
        end

        if #items == 0 then
            return message("Repository is empty.")
        end

        list(_("Extensions"), items)
    end)
end

function Plugin:showRepoUrlDialog()
    local dialog

    dialog = InputDialog:new({
        title = _("Extension Repository index.json URL"),
        input = G_reader_settings:readSetting("bookfetch_ext_repo") or "",
        input_hint = "https://raw.githubusercontent.com/<user>/<repo>/main/index.json",
        buttons = {
            {
                {
                    text = _("Cancel"),
                    id = "close",
                    callback = function()
                        UIManager:close(dialog)
                    end,
                },
                {
                    text = _("Save"),
                    is_enter_default = true,
                    callback = function()
                        local value = dialog:getInputText()
                        UIManager:close(dialog)

                        G_reader_settings:saveSetting("bookfetch_ext_repo", value)
                        G_reader_settings:flush()
                        message(_("Extension repository URL saved."))
                    end,
                },
            },
        },
    })

    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function Plugin:showZLibLogin()
    local dialog

    dialog = MultiInputDialog:new({
        title = _("Z-Library Account & Domain"),
        fields = {
            {
                text = G_reader_settings:readSetting("bookfetch_zlib_domain")
                    or "https://z-library.sk",
                hint = _("Personal Domain (e.g. https://z-library.sk)"),
            },
            {
                text = "",
                hint = _("Email"),
            },
            {
                text = "",
                text_type = "password",
                hint = _("Password"),
            },
        },
        buttons = {
            {
                {
                    text = _("Cancel"),
                    id = "close",
                    callback = function()
                        UIManager:close(dialog)
                    end,
                },
                {
                    text = _("Log In"),
                    is_enter_default = true,
                    callback = function()
                        local fields = dialog:getFields()
                        local domain = fields[1]
                        local email = fields[2]
                        local password = fields[3]

                        UIManager:close(dialog)

                        if email == "" or password == "" then
                            return message("Please enter both email and password.")
                        end

                        online(function()
                            Trapper:info("Logging into Z-Library…")

                            local ok, err = Sources.zlibraryLogin(
                                domain,
                                email,
                                password
                            )

                            if ok then
                                message("Z-Library login successful!")
                            else
                                message("Login failed: " .. tostring(err))
                            end
                        end)
                    end,
                },
            },
        },
    })

    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function Plugin:showLibGenMirror()
    local dialog

    dialog = InputDialog:new({
        title = _("Custom LibGen Mirror (Optional)"),
        input = G_reader_settings:readSetting("bookfetch_libgen_mirror") or "",
        input_hint = "https://libgen.is",
        buttons = {
            {
                {
                    text = _("Cancel"),
                    id = "close",
                    callback = function()
                        UIManager:close(dialog)
                    end,
                },
                {
                    text = _("Save"),
                    is_enter_default = true,
                    callback = function()
                        local value = dialog:getInputText()
                        UIManager:close(dialog)

                        G_reader_settings:saveSetting("bookfetch_libgen_mirror", value)
                        G_reader_settings:flush()
                        message(_("LibGen mirror saved."))
                    end,
                },
            },
        },
    })

    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function Plugin:runQueue()
    if self.busy then
        return
    end

    self.busy = true

    online(function()
        local base_dir = folder()
        UIManager:preventStandby()

        local ok, err = pcall(function()
            local q = queue()

            while q[1] do
                local file = q[1]
                local target_dir = folder(file.subfolder)
                local dest_path = target_dir .. "/" .. file.name

                local function progress(downloaded, total)
                    return Trapper:info(string.format(
                        "%s\n%s of %s\n%d item(s) in queue. Tap to pause.",
                        file.name,
                        util.getFriendlySize(downloaded),
                        total and util.getFriendlySize(total) or "?",
                        #q
                    ))
                end

                if progress(0, file.size) == false then
                    error("paused", 0)
                end

                if not lfs.attributes(dest_path) then
                    if file.is_manga then
                        local extension

                        for _, item in ipairs(Extensions.loaded) do
                            if item.id == file.ext_id then
                                extension = item
                                break
                            end
                        end

                        assert(
                            extension,
                            "Extension '" .. tostring(file.ext_id) .. "' is not installed."
                        )

                        local page_urls, referer = extension.pages(file.chapter_data)

                        Net.downloadPagesAsCBZ(
                            page_urls,
                            dest_path,
                            referer,
                            function(page, total_pages)
                                return Trapper:info(string.format(
                                    "%s\nPage %d of %d\n%d item(s) in queue. Tap to pause.",
                                    file.name,
                                    page,
                                    total_pages,
                                    #q
                                ))
                            end
                        )
                    else
                        Net.download(file.url, dest_path, progress)
                    end
                end

                table.remove(q, 1)
                save(q)
            end
        end)

        UIManager:allowStandby()
        self.busy = false

        if ok then
            message("Finished. Files are in " .. base_dir)
        else
            message(
                "Stopped: " .. tostring(err)
                    .. "\nStart the queue again to resume."
            )
        end
    end)
end

function Plugin:showQueue()
    local q = queue()
    local menu

    local items = {
        {
            text = _("▶ Start or resume"),
            bold = true,
            callback = function()
                UIManager:close(menu)
                self:runQueue()
            end,
        },
        {
            text = _("✕ Clear the queue"),
            callback = function()
                save({})
                UIManager:close(menu)
            end,
        },
    }

    for _, file in ipairs(q) do
        items[#items + 1] = {
            text = file.name,
            mandatory = file.size and util.getFriendlySize(file.size) or "?",
        }
    end

    menu = list(_("Download queue"), items)
end

function Plugin:init()
    Extensions.reload()
    self.ui.menu:registerToMainMenu(self)
end

function Plugin:addToMainMenu(menu_items)
    local items = {}

    local sources = {
        { "zlibrary", "Z-Library" },
        { "libgen", "Library Genesis" },
        { "gutenberg", "Project Gutenberg" },
        { "archive", "Internet Archive" },
        { "arxiv", "arXiv" },
    }

    for _, source in ipairs(sources) do
        items[#items + 1] = {
            text = source[2],
            callback = function()
                self:search(source[1], source[2])
            end,
        }
    end

    -- Dynamically list all installed Lua extensions.
    if #Extensions.loaded > 0 then
        for i, extension in ipairs(Extensions.loaded) do
            items[#items + 1] = {
                text = extension.name,
                separator = i == 1,
                callback = function()
                    self:searchExtension(extension)
                end,
            }
        end
    end

    items[#items + 1] = {
        text = _("Download queue"),
        separator = true,
        callback = function()
            self:showQueue()
        end,
    }

    items[#items + 1] = {
        text = _("Browse extensions"),
        callback = function()
            self:showExtensionManager()
        end,
    }

    items[#items + 1] = {
        text = _("Settings"),
        sub_item_table = {
            {
                text = _("Extension repo URL"),
                callback = function()
                    self:showRepoUrlDialog()
                end,
            },
            {
                text = _("Z-Library login & domain"),
                callback = function()
                    self:showZLibLogin()
                end,
            },
            {
                text = _("Library Genesis mirror"),
                callback = function()
                    self:showLibGenMirror()
                end,
            },
        },
    }

    menu_items.bookfetch = {
        text = _("BookFetch"),
        sorting_hint = "search",
        sub_item_table = items,
    }
end

return Plugin