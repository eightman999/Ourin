local fixture = {}

function fixture.response(wire, value)
    local charset = assert(wire:match("\r\nCharset: ([^\r]+)"))
    return "SHIORI/3.0 200 OK\r\nCharset: " .. charset .. "\r\nValue: " .. value .. "\r\n\r\n"
end

return fixture
