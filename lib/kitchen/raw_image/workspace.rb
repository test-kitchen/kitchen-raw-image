# frozen_string_literal: true

require "digest"
require "fileutils"
require "monitor"
require "securerandom"
require "tempfile"

module Kitchen
  module RawImage
    class Workspace
      TOKEN = /\A[0-9a-f]{32}\z/

      def initialize(root, name)
        raise ActionFailed, "Invalid instance name" unless /\A[\w-]+\z/.match?(name)

        @root = File.join(File.realpath(root), ".kitchen", "raw-image")
        @name = name
        @monitor = Monitor.new
      end

      def synchronize
        nested = @monitor.mon_owned?
        @monitor.synchronize do
          return yield if nested

          FileUtils.mkdir_p(@root, mode: 0o700)
          raise ActionFailed, "Workspace may not be a symbolic link" unless File.realpath(@root) == @root

          lock = File.join(@root, "#{@name}.lock")
          File.open(lock, File::RDWR | File::CREAT | File::NOFOLLOW, 0o600) do |file|
            file.flock(File::LOCK_EX)
            yield
          end
        end
      end

      def create(state, source, expected)
        path = File.realpath(source)
        raise ActionFailed, "Source must be a local raw disk image or .xz file" unless File.file?(path)
        unless /\A[0-9a-f]{64}\z/i.match?(expected.to_s)
          raise ActionFailed, "An expected SHA-256 digest is required"
        end

        token = SecureRandom.hex(16)
        directory = instance_directory(token)
        Dir.mkdir(directory, 0o700)
        begin
          raw = File.join(directory, "disk.img")
          input = source.end_with?(".xz") ? File.join(directory, "input.xz") : raw
          File.open(path, "rb") do |original|
            File.open(input, File::WRONLY | File::CREAT | File::EXCL, 0o600) do |copy|
              IO.copy_stream(original, copy)
            end
          end
          actual = Digest::SHA256.file(input).hexdigest
          unless actual == expected.downcase
            raise ActionFailed, "Source SHA-256 mismatch: expected #{expected}, found #{actual}"
          end

          if input != raw
            File.open(raw, File::WRONLY | File::CREAT | File::EXCL, 0o600) do |out|
              xz("-dc", "--", input, out: out)
            end
            File.unlink(input)
          end
          Dir.mkdir(File.join(directory, "staging"), 0o700)
          yield directory
          state[:raw_image_id] = token
          state[:raw_image_source] = path
          state[:raw_image_sha256] = actual
        ensure
          FileUtils.remove_entry_secure(directory) unless state[:raw_image_id] == token
        end
      rescue SystemCallError => e
        raise ActionFailed, e.message
      end

      def directory(state)
        path = instance_directory(state.fetch(:raw_image_id, nil))
        unless File.directory?(path) && File.realpath(path) == path && File.file?(File.join(path, "disk.img"))
          raise ActionFailed, "Private work image is missing"
        end

        path
      end

      def converge(directory)
        marker = File.join(directory, "converged")
        FileUtils.rm_f(marker)
        yield directory
        File.write(marker, "")
      end

      def converged?(directory)
        File.file?(File.join(directory, "converged"))
      end

      def destroy(state)
        token = state[:raw_image_id]
        return unless token

        path = instance_directory(token)
        FileUtils.remove_entry_secure(path) if File.directory?(path) && !File.symlink?(path)
        state.delete(:raw_image_id)
        state.delete(:raw_image_source)
        state.delete(:raw_image_sha256)
      end

      def export(directory, destination, source)
        parent = File.realpath(File.dirname(destination))
        target = File.join(parent, File.basename(destination))
        unless target.end_with?(".img", ".raw", ".img.xz", ".raw.xz", ".tar") && !target.start_with?("#{@root}/")
          raise ActionFailed, "Export must be a raw image, .xz-compressed image or .tar outside the image workspace"
        end
        if target == source || (File.exist?(target) && File.exist?(source) && File.identical?(target, source))
          raise ActionFailed, "Export would overwrite the source image"
        end

        Tempfile.create(".raw-image-", parent) do |candidate|
          if target.end_with?(".tar")
            stream({}, "tar", "-C", directory, "-cf", "-", "disk.img", out: candidate)
          elsif target.end_with?(".xz")
            xz("-zc", "-T0", "--", File.join(directory, "disk.img"), out: candidate)
          else
            IO.copy_stream(File.join(directory, "disk.img"), candidate)
          end
          candidate.fsync
          File.rename(candidate.path, target)
        end
        target
      rescue SystemCallError => e
        raise ActionFailed, e.message
      end

      private

      def instance_directory(token)
        raise ActionFailed, "Instance has no private work image; run kitchen create" unless TOKEN.match?(token.to_s)

        File.join(@root, "#{@name}-#{token}")
      end

      def xz(*args, out:)
        stream({ "XZ_DEFAULTS" => nil, "XZ_OPT" => nil }, "xz", *args, out: out)
      end

      def stream(env, command, *args, out:)
        pid = Process.spawn(env, command, *args, out: out)
        _, result = Process.wait2(pid)
        pid = nil
        raise ActionFailed, "#{command} failed (#{result})" unless result.success?
      ensure
        if pid
          begin
            Process.kill("TERM", pid)
          rescue Errno::ESRCH
            # The process has already exited.
          ensure
            Process.wait(pid)
          end
        end
      end
    end
  end
end
