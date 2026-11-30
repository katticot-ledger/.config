-- Append-only timestamped log with 5 MiB rotation. Never raises: logging must not break the caller.
local M = {MAX_BYTES = 5 * 1024 * 1024}
function M.write(path, message)
    pcall(function()
        local existing = io.open(path, 'r')
        if existing then
            local size = existing:seek('end') or 0
            existing:close()
            if size >= M.MAX_BYTES then os.rename(path, path .. '.1') end
        end
        local file = io.open(path, 'a')
        if not file then return end
        file:write(os.date('!%Y-%m-%dT%H:%M:%SZ'), ' ', (tostring(message):gsub('[\r\n]+', ' ')), '\n')
        file:close()
    end)
end
return M
