local app, entry, directory = ...
local template = (arg[0] and arg[0]:match("^(.*)/deploy/check_protocol%.lua$")) or "../server_template"
package.path = template .. "/src/lualib/?.lua;" .. template .. "/src/lualib/base/?.lua;" ..
    template .. "/3rd/lua-protobuf/?.lua;" .. package.path
package.cpath = template .. "/luaclib/?.so;" .. package.cpath
require("helper.protobuf").load(directory or "../../common/proto", entry)
local codec = require("network.protocol"):new()
codec:init(app)
codec:validate()
