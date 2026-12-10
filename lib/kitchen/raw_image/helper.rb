# frozen_string_literal: true

require "json"
require "securerandom"

module Kitchen
  module RawImage
    class Helper
      attr_reader :root_partition, :mounts, :platform

      def initialize(image, partition, mounts: {}, platform: "linux/arm64")
        unless /\Asha256:[0-9a-f]{64}\z/.match?(image.to_s)
          raise ActionFailed, "helper_image must be a locally built Docker image ID (sha256:...)"
        end
        unless partition.to_s == "disk" || partition_number?(partition)
          raise ActionFailed, "Set root_partition to a positive partition number or 'disk'"
        end
        unless platform.is_a?(String) && /\Alinux\/[a-z0-9]+(?:\/[a-z0-9]+)?\z/.match?(platform)
          raise ActionFailed, "helper_platform must be a Linux Docker platform, such as linux/amd64 or linux/arm/v7"
        end
        unless mounts.is_a?(Hash) && mounts.all? { |path, number| mount_path?(path.to_s) && partition_number?(number) }
          raise ActionFailed, "mounts must map absolute guest directories to positive partition numbers"
        end
        @mounts = mounts.to_h { |path, number| [path.to_s, number.to_s] }
        partitions = [partition.to_s, *@mounts.values]
        if partitions.uniq != partitions || (partition.to_s == "disk" && !@mounts.empty?)
          raise ActionFailed, "Each mount must select a different partition, and 'disk' cannot have additional mounts"
        end

        @image = image
        @root_partition = partition.to_s
        @platform = platform
      end

      def run(directory, operation, *arguments, out: $stdout)
        name = "kitchen-raw-image-#{SecureRandom.hex(12)}"
        disk = File.join(directory, "disk.img")
        staging = File.join(directory, "staging")
        read_only = %w[inspect metadata].include?(operation)
        argv = [
          "docker", "run", "--rm", "--name", name, "--pull", "never", "--platform", platform,
          "--cap-add", "SYS_ADMIN", "--cap-drop", "NET_RAW",
          "--device-cgroup-rule", "b 7:* rwm", "--device-cgroup-rule", "c 10:237 rwm",
          "--security-opt", "seccomp=unconfined",
          "--mount", bind(disk, "/disk.img", read_only: read_only),
          "--mount", bind(staging, "/staging"),
        ]
        # The Docker AppArmor profile denies loop filesystem mounts.
        argv += ["--security-opt", "apparmor=unconfined"] if apparmor_enabled?
        argv += ["--network", "none"] if read_only || operation == "prepare"
        layout = mounts.empty? ? [] : ["--mounts", JSON.generate(mounts)]
        pid = Process.spawn(*argv, @image, operation, root_partition, *layout, *arguments, out: out)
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

      def partition_number?(value)
        /\A[1-9][0-9]*\z/.match?(value.to_s)
      end

      def mount_path?(path)
        return false unless path.start_with?("/")

        components = path.delete_prefix("/").split("/", -1)
        return false if components.empty? || components.any? { |part| part.empty? || %w[. ..].include?(part) || part.include?("\0") }

        %w[/dev /proc /run /sys /opt/cinc].none? do |reserved|
          path == reserved || path.start_with?("#{reserved}/")
        end
      end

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
