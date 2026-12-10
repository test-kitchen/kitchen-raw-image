# frozen_string_literal: true

require "fileutils"

policy = "/usr/sbin/policy-rc.d"
backup = "/usr/sbin/.kitchen-raw-image-policy-rc.d"
marker = "/run/kitchen/.policy-override"
contents = "#!/opt/cinc/embedded/bin/ruby\nexit 101\n"
restore = lambda do
  next unless File.file?(marker)

  File.unlink(policy) if !File.symlink?(policy) && File.file?(policy) && File.binread(policy) == contents
  File.rename(backup, policy) if File.exist?(backup) || File.symlink?(backup)
  File.unlink(marker)
end
%w[HUP INT TERM].each { |signal| Signal.trap(signal) { raise SignalException, signal } }
restore.call
raise "Package service policy backup already exists" if File.exist?(backup) || File.symlink?(backup)

begin
  File.write(marker, "", mode: "wx", perm: 0o600)
  File.rename(policy, backup) if File.exist?(policy) || File.symlink?(policy)
  File.write(policy, contents, mode: "wx", perm: 0o755)
  ENV.update("DEBIAN_FRONTEND" => "noninteractive", "SYSTEMD_OFFLINE" => "1")
  exit(system("/opt/cinc/bin/cinc-client", "-z", *ARGV) ? 0 : 1)
ensure
  restore.call
end
