_G.utils = {}

-- Register native package commands and build hooks before plugin installation.
require("utils.pack_manager")

utils.func = require("utils.func")
setmetatable(utils, { __index = utils.func })

utils.toggles = require("utils.toggles")
utils.bufdelete = require("utils.bufdelete")
utils.fold = require("utils.fold")
utils.term = require("utils.terminal")
utils.dashboard = require("utils.dashboard")
utils.filter = require("utils.filter")
utils.media_preview = require("utils.media_preview")

require("utils.viewsaver")
