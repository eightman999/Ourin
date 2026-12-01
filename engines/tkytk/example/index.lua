local helper = require("helper")
local statePath
local count = 0

function load(directory)
    statePath = directory .. "counter.txt"
    local file = io.open(statePath, "r")
    if file then
        count = tonumber(file:read("*l")) or 0
        file:close()
    end
    print("fixture load output")
    return true
end

function request(wire)
    local id = wire:match("\r\nID: ([^\r]+)")
    if id == "Raise" then error("fixture error") end
    if id == "Malformed" then return "fixture response without framing" end
    if id == "NoValue" then return nil end
    if id == "Framing" then return "SHIORI/3.0 204 No Content\r\n\r\ninjected" end
    if id == "OnBoot" then
        count = count + 1
        io.stdout:write("fixture request output\n")
        io.stdout:flush()
        return helper.response(wire, "\\0" .. tostring(count) .. "\\e")
    end
    if id == "OnEcho" then return helper.response(wire, wire:match("\r\nReference0: ([^\r]+)")) end
    if id == "version" then return helper.response(wire, _VERSION .. "/" .. tostring(bit32.band(7, 6))) end
    return "SHIORI/3.0 204 No Content\r\n\r\n"
end

function unload()
    local file = assert(io.open(statePath, "w"))
    file:write(tostring(count), "\n")
    file:close()
    return true
end
