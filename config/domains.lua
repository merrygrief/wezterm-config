local wezterm = require('wezterm')
local platform = require('utils.platform')

---@type Config
local options = {
   -- ref: https://wezfurlong.org/wezterm/config/lua/SshDomain.html
   ssh_domains = {},
   exec_domains = {},

   -- ref: https://wezfurlong.org/wezterm/multiplexing.html#unix-domains
   unix_domains = {},

   -- ref: https://wezfurlong.org/wezterm/config/lua/WslDomain.html
   wsl_domains = {},
}

if platform.is_win then
   -- Use local OpenSSH so mux-is-process-stateful can inspect its PID.
   -- remote_address may be an OpenSSH Host alias; username and port are optional.
   local servers = {
      {
         name = 'ssh:196',
         username = 'root',
         remote_address = '139.168.200.196',
      },
      {
         name = 'ssh:128',
         username = 'root',
         remote_address = '139.168.200.128',
      },
      {
         name = 'ssh:6',
         username = 'root',
         remote_address = '139.168.200.6',
      },
   }

   for _, server in ipairs(servers) do
      local args = { 'ssh.exe' }
      if server.port then
         table.insert(args, '-p')
         table.insert(args, tostring(server.port))
      end
      -- The SCP helper identifies the destination by its user@host argument.
      local target = server.remote_address
      if server.username then
         target = server.username .. '@' .. target
      end
      table.insert(args, target)

      table.insert(options.exec_domains, wezterm.exec_domain(server.name, function(cmd)
         cmd.args = args
         cmd.cwd = wezterm.home_dir
         return cmd
      end))
   end

   options.wsl_domains = {
      {
         name = 'wsl:openSUSE-bash',
         distribution = 'openSUSE-Tumbleweed',
         username = 'root',
         default_cwd = '/root',
         default_prog = { 'bash', '-l' },
      },
   }
end

return options
