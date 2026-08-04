local WidgetContainer = require("ui/widget/container/widgetcontainer")
local UIManager = require("ui/uimanager")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local NetworkMgr = require("ui/network/manager")
local LuaSettings = require("luasettings")
local DataStorage = require("datastorage")
local lfs = require("libs/libkoreader-lfs")
local ltn12 = require("ltn12")
local socket_url = require("socket.url")
local http = require("socket.http")
local https = require("ssl.https")
local mime = require("mime")
local logger = require("logger")
local T = require("ffi/util").template
local _ = require("gettext")

local OpdsPull = WidgetContainer:extend{
    name = "opdspull",
}

function OpdsPull:init()
    self.cfg = LuaSettings:open(DataStorage:getSettingsDir() .. "/opdspull.lua")
    if self.cfg:readSetting("auto_pull") == nil then
        self.cfg:saveSetting("auto_pull", true)
        self.cfg:flush()
    end
    self.ui.menu:registerToMainMenu(self)
    -- auto-pull once per session, only if already online (never forces WiFi at startup)
    if not OpdsPull._auto_done and self.cfg:isTrue("auto_pull") and self.cfg:readSetting("server") then
        OpdsPull._auto_done = true
        UIManager:scheduleIn(3, function()
            if NetworkMgr:isConnected() then self:doPull(true) end
        end)
    end
end

function OpdsPull:addToMainMenu(menu_items)
    menu_items.opds_pull = {
        text = _("OPDS book pull"),
        sorting_hint = "tools",
        sub_item_table = {
            {
                text = _("Pull new books now"),
                keep_menu_open = true,
                callback = function() self:pull(false) end,
            },
            {
                text = _("Auto-pull on startup"),
                checked_func = function() return self.cfg:isTrue("auto_pull") end,
                callback = function()
                    self.cfg:toggle("auto_pull")
                    self.cfg:flush()
                end,
            },
            {
                text = _("Server settings"),
                sub_item_table = {
                    self:strItem(_("Server URL"), "server", ""),
                    self:strItem(_("Username"), "username", ""),
                    self:strItem(_("Password"), "password", "", true),
                    self:strItem(_("Download folder"), "folder", ""),
                },
            },
            {
                text = _("Reset downloaded-books memory"),
                keep_menu_open = true,
                callback = function()
                    self.cfg:saveSetting("seen", {})
                    self.cfg:flush()
                    UIManager:show(InfoMessage:new{ text = _("Cleared. Next pull re-fetches all recent books.") })
                end,
            },
        },
    }
end

-- Menu item that edits a single string setting via an input dialog.
function OpdsPull:strItem(title, key, default, mask)
    return {
        text_func = function()
            local v = self.cfg:readSetting(key)
            if v == nil or v == "" then v = default end
            if mask and v and v ~= "" then v = ("*"):rep(#v) end
            return T("%1: %2", title, (v ~= nil and v ~= "") and v or _("(not set)"))
        end,
        keep_menu_open = true,
        callback = function(touchmenu_instance)
            local dialog
            dialog = InputDialog:new{
                title = title,
                input = self.cfg:readSetting(key) or default or "",
                buttons = {{
                    { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
                    {
                        text = _("Save"),
                        is_enter_default = true,
                        callback = function()
                            self.cfg:saveSetting(key, dialog:getInputText())
                            self.cfg:flush()
                            UIManager:close(dialog)
                            if touchmenu_instance then touchmenu_instance:updateItems() end
                        end,
                    },
                }},
            }
            UIManager:show(dialog)
            dialog:onShowKeyboard()
        end,
    }
end

function OpdsPull:pull(silent)
    local server = self.cfg:readSetting("server")
    local user = self.cfg:readSetting("username")
    local pass = self.cfg:readSetting("password")
    if not server or server == "" or not user or user == "" or not pass or pass == "" then
        if not silent then
            UIManager:show(InfoMessage:new{
                text = _("Set the server URL, username and password first:\nTools \226\134\146 OPDS book pull \226\134\146 Server settings."),
            })
        end
        return
    end
    if not silent then
        UIManager:show(InfoMessage:new{ text = _("Pulling from OPDS\226\128\166"), timeout = 2 })
    end
    NetworkMgr:runWhenOnline(function() self:doPull(silent) end)
end

function OpdsPull:doPull(silent)
    local server = (self.cfg:readSetting("server") or ""):gsub("/+$", "")
    local user = self.cfg:readSetting("username")
    local pass = self.cfg:readSetting("password")
    local folder = self.cfg:readSetting("folder")
    if not folder or folder == "" then
        folder = (G_reader_settings:readSetting("home_dir") or ".") .. "/OPDS-Books"
    end
    lfs.mkdir(folder)
    local auth = "Basic " .. mime.b64(user .. ":" .. pass)

    local body = {}
    local ok, code = self:request(server .. "/opds/new", auth, ltn12.sink.table(body))
    if not ok or code ~= 200 then
        if not silent then
            UIManager:show(InfoMessage:new{ text = T(_("Could not reach the server (HTTP %1)."), tostring(code)) })
        end
        return
    end
    local feed = table.concat(body)

    local seen = self.cfg:readSetting("seen") or {}
    local new_count, fail = 0, 0
    for entry in feed:gmatch("<entry>(.-)</entry>") do
        local href = entry:match('href="([^"]-/opds/download/%d+/epub/)"')
        if href then
            local id = href:match("/opds/download/(%d+)/")
            if id and not seen[id] then
                local title = self:unescape(entry:match("<title>(.-)</title>") or ("book-" .. id))
                local path = folder .. "/" .. self:sanitize(title) .. ".epub"
                local url = href:match("^https?://") and href or (server .. href)
                if self:download(url, auth, path) then
                    seen[id] = true
                    new_count = new_count + 1
                    logger.info("opdspull: pulled book id", id)
                else
                    fail = fail + 1
                    logger.warn("opdspull: failed book id", id)
                end
            end
        end
    end
    self.cfg:saveSetting("seen", seen)
    self.cfg:flush()

    if not silent or new_count > 0 then
        local msg
        if new_count > 0 then
            msg = T(_("Pulled %1 new book(s) to:\n%2"), new_count, folder)
        else
            msg = _("No new books.")
        end
        if fail > 0 then msg = msg .. "\n" .. T(_("%1 download(s) failed \226\128\148 will retry next pull."), fail) end
        UIManager:show(InfoMessage:new{ text = msg })
    end
end

function OpdsPull:request(url, auth, sink)
    local parsed = socket_url.parse(url)
    local requester = (parsed.scheme == "https") and https or http
    -- NB: luasec's ssl.https rejects any request that sets `redirect` truthy
    -- ("redirect not supported"); we never set it and rely on non-redirecting endpoints.
    local ok, code = requester.request{
        url = url,
        method = "GET",
        headers = { ["Authorization"] = auth },
        sink = sink,
        verify = "none",
        protocol = "any",
    }
    return ok, code
end

function OpdsPull:download(url, auth, path)
    local f = io.open(path, "wb")
    if not f then return false end
    local ok, code = self:request(url, auth, ltn12.sink.file(f))
    if ok and code == 200 then return true end
    os.remove(path)
    return false
end

function OpdsPull:sanitize(s)
    s = s:gsub('[/\\:%*%?"<>|]', "_"):gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
    if #s > 120 then s = s:sub(1, 120) end
    if s == "" then s = "book" end
    return s
end

function OpdsPull:unescape(s)
    return (s:gsub("&amp;", "&"):gsub("&lt;", "<"):gsub("&gt;", ">")
             :gsub("&quot;", '"'):gsub("&#39;", "'"):gsub("&apos;", "'"))
end

return OpdsPull
