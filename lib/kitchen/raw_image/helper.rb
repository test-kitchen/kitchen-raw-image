# frozen_string_literal: true

require "securerandom"

module Kitchen
  module RawImage
    class Helper
      attr_reader :root_partition

      def initialize(image, partition)
        unless /\Asha256:[0-9a-f]{64}\z/.match?(image.to_s)
          raise ActionFailed, "helper_image must be a locally built Docker image ID (sha256:...)"
        end
        unless /\A[1-9][0-9]*\z/.match?(partition.to_s)
          raise ActionFailed, "Set root_partition to an explicit positive partition number"
        end

        @image = image
        @root_partition = partition.to_s
      end

      def run(directory, operation, *arguments, out: $stdout)
        name = "kitchen-raw-image-#{SecureRandom.hex(12)}"
        disk = File.join(directory, "disk.img")
        staging = File.join(directory, "staging")
        read_only = %w[inspect metadata].include?(operation)
        argv = [
          "docker", "run", "--rm", "--name", name, "--pull", "never", "--platform", "linux/arm64",
          "--cap-add", "SYS_ADMIN", "--cap-drop", "NET_RAW",
          "--device-cgroup-rule", "b 7:* rwm", "--device-cgroup-rule", "c 10:237 rwm",
          "--security-opt", "seccomp=unconfined",
          "--mount", bind(disk, "/disk.img", read_only: read_only),
          "--mount", bind(staging, "/staging"),
        ]
        # The Docker AppArmor profile denies loop filesystem mounts.
        argv += ["--security-opt", "apparmor=unconfined"] if apparmor_enabled?
        argv += ["--network", "none"] if read_only
        pid = Process.spawn(*argv, @image, operation, root_partition, *arguments, out: out)
        _, result = Process.wait2(pid)
        pid = nil
        result
      ensure
        if pid
          system("docker", "rm", "--force", name, out: File::NULL)
          Process.wait(pid)
        end
      end

      private

      def apparmor_enabled?
        output = IO.popen(["docker", "info", "--format", "{{range .SecurityOptions}}{{println .}}{{end}}"], &:read)
        output.lines.any? { |option| option.start_with?("name=apparmor") }
      end

      def bind(source, destination, read_only: false)
        # --mount parses CSV, including commas and quotes in host paths.
        require "csv"
        CSV.generate_line(
          ["type=bind", "src=#{source}", "dst=#{destination}", ("readonly" if read_only)].compact,
          row_sep: ""
        )
      end
    end
  end
end
