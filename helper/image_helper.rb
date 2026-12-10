# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "open3"

class ImageHelper
  DISK = "/disk.img"
  ROOT = "/rootfs"
  STAGING = "/staging"
  CINC = "/opt/cinc"
  RUNTIME = "/run/kitchen"
  RUBY = "#{CINC}/embedded/bin/ruby"
  FILESYSTEMS = { "ext2" => "", "ext3" => ",noload", "ext4" => ",noload", "vfat" => "" }.freeze

  def initialize(operation, partition, layout = {})
    @operation = operation
    @partition = partition
    @layout = layout
    @mounts = []
  end

  def run(args)
    start, length = geometry(@partition)
    extra = @layout.transform_values { |index| geometry(index) }
    prepare_devices
    Dir.mkdir(ROOT)
    mount_filesystem(ROOT, start, length, root: true)
    extra.sort_by { |path, _range| path.count("/") }.each do |path, range|
      mount_filesystem(mount_target(path), *range)
    end
    validate_root
    case @operation
    when "inspect", "prepare" then nil
    when "metadata" then metadata(start, length)
    else
      prepare_chroot
      dispatch(args)
    end
  ensure
    cleanup
  end

  private

  def command(*argv)
    raise "Failed: #{argv.first}" unless system(*argv)
  end

  def capture(*argv)
    output, status = Open3.capture2(*argv)
    raise "Failed: #{argv.first}" unless status.success?

    output
  end

  def geometry(partition)
    return [0, File.size(DISK)] if partition == "disk"

    pairs = @partitions ||= data_partitions
    pairs.fetch("#{DISK}#{partition}") { raise "No data partition at index #{partition}" }
  end

  def data_partitions
    table = JSON.parse(capture("sfdisk", "--json", DISK)).fetch("partitiontable")
    unless %w[dos gpt].include?(table["label"]) && table["unit"] == "sectors" && table["sectorsize"] == 512
      raise "Expected a 512-byte-sector MBR or GPT disk image"
    end
    entries = table.fetch("partitions").reject do |entry|
      table["label"] == "dos" && [0x05, 0x0f, 0x85].include?(entry.fetch("type").to_i(16))
    end
    ranges = entries.to_h { |entry| [entry.fetch("node"), partition_range(entry)] }
    if ranges.size != entries.size || ranges.values.sort.each_cons(2).any? { |(start, length), (next_start, _)| start + length > next_start }
      raise "Data partitions overlap or repeat in the partition table"
    end

    ranges
  end

  def partition_range(entry)
    offset, length = entry.values_at("start", "size").map { |value| Integer(value) * 512 }
    raise "Unsupported partition geometry" unless offset.positive? && length.positive? && offset + length <= File.size(DISK)

    [offset, length]
  end

  def mount_filesystem(target, offset, length, root: false)
    type = capture("blkid", "-p", "-O", offset.to_s, "-S", length.to_s, "-s", "TYPE", "-o", "value", DISK).strip
    unless FILESYSTEMS.key?(type) && (!root || type != "vfat")
      raise "Unsupported filesystem #{type.inspect} at #{target.delete_prefix(ROOT)}"
    end

    options = "loop,offset=#{offset},sizelimit=#{length}"
    options += ",ro#{FILESYSTEMS.fetch(type)}" if %w[inspect metadata].include?(@operation)
    mount(target, "-t", type, "-o", options, DISK)
  end

  def mount_target(path)
    path.delete_prefix("/").split("/").reduce(ROOT) do |parent, component|
      target = File.join(parent, component)
      if @operation == "prepare" && !File.exist?(target) && !File.symlink?(target)
        Dir.mkdir(target)
      end
      unless File.directory?(target) && !File.symlink?(target)
        raise "Mount point must be a real guest directory: #{path}"
      end

      target
    end
  end

  def prepare_devices
    command("mknod", "-m", "0600", "/dev/loop-control", "c", "10", "237") unless File.chardev?("/dev/loop-control")
    256.times do |minor|
      path = "/dev/loop#{minor}"
      command("mknod", "-m", "0600", path, "b", "7", minor.to_s) unless File.blockdev?(path)
    end
  end

  def mount(target, *args)
    command("mount", *args, target)
    @mounts << target
  end

  def guest_path(path)
    pending = path.split("/").reject(&:empty?)
    resolved = []
    links = 0
    until pending.empty?
      name = pending.shift
      next if name == "."
      if name == ".."
        resolved.pop
        next
      end
      candidate = File.join(ROOT, *resolved, name)
      if File.symlink?(candidate)
        links += 1
        raise "Too many guest symlinks" if links > 40

        target = File.readlink(candidate)
        resolved.clear if target.start_with?("/")
        pending = target.split("/").reject(&:empty?) + pending
      else
        File.lstat(candidate)
        resolved << name
      end
    end
    File.join(ROOT, *resolved)
  end

  def validate_root
    helper_architecture = elf_architecture("/bin/sh")
    guest_architecture = elf_architecture(guest_path("/bin/sh"))
    unless guest_architecture == helper_architecture
      raise "Guest shell architecture (#{guest_architecture.join(', ')}) does not match the helper " \
        "(#{helper_architecture.join(', ')}); build and select a helper for the guest platform"
    end

    fstab = begin
      guest_path("/etc/fstab")
    rescue Errno::ENOENT
      return
    end
    raise "Guest fstab must be a regular file" unless File.file?(fstab)

    File.foreach(fstab) do |line|
      next if line.lstrip.start_with?("#")

      path = line.split[1]
      if (path == "/boot" || path&.start_with?("/boot/")) && !@layout.key?(path)
        raise "Configure the separate boot filesystem #{path} in driver.mounts"
      end
    end
  end

  def elf_architecture(path)
    fields = capture("readelf", "-h", path).lines.filter_map do |line|
      match = line.match(/\A\s*(?:Class|Data|Machine):\s*(.+?)\s*\z/)
      match[1] if match
    end
    raise "Could not determine ELF architecture for #{path}" unless fields.size == 3

    fields
  end

  def range_hash(offset, length)
    digest = Digest::SHA256.new
    File.open(DISK, "rb") do |disk|
      disk.seek(offset)
      while length.positive?
        chunk = disk.read([length, 1024 * 1024].min)
        raise "Short image read" unless chunk

        digest.update(chunk)
        length -= chunk.bytesize
      end
    end
    digest.hexdigest
  end

  def metadata(start, length)
    size = File.size(DISK)
    puts JSON.generate(image_bytes: size, start_bytes: start, root_bytes: length,
      prefix_sha256: range_hash(0, start), suffix_sha256: range_hash(start + length, size - start - length))
  end

  def prepare_chroot
    %w[run dev proc sys].each do |path|
      guest = "#{ROOT}/#{path}"
      raise "Missing Linux mount directory /#{path}" unless File.directory?(guest) && !File.symlink?(guest)
    end

    mount("#{ROOT}/run", "-t", "tmpfs", "-o", "mode=0755,nosuid,nodev", "tmpfs")
    resolver = "#{ROOT}/run/systemd/resolve"
    FileUtils.mkdir_p([resolver, "#{ROOT}#{RUNTIME}"])
    FileUtils.cp("/usr/local/lib/kitchen/guest_cinc.rb", "#{ROOT}/run/guest_cinc.rb") if @operation == "converge"
    stat = File.stat(STAGING)
    @staging_owner = "#{stat.uid}:#{stat.gid}"
    mount("#{ROOT}#{RUNTIME}", "--bind", STAGING)
    %w[resolv.conf stub-resolv.conf].each { |name| FileUtils.cp("/etc/resolv.conf", "#{resolver}/#{name}") }
    path = "#{ROOT}/etc/resolv.conf"
    mount(path, "--bind", "/etc/resolv.conf") if File.file?(path) && File.realpath(path) == path

    mount("#{ROOT}/dev", "-t", "tmpfs", "-o", "mode=0755,nosuid", "tmpfs")
    { "null" => 3, "zero" => 5, "full" => 7, "random" => 8, "urandom" => 9 }.each do |name, minor|
      command("mknod", "-m", "0666", "#{ROOT}/dev/#{name}", "c", "1", minor.to_s)
    end
    File.symlink("/proc/self/fd", "#{ROOT}/dev/fd")
    %w[proc sysfs].zip(%w[proc sys]).each do |type, path|
      mount("#{ROOT}/#{path}", "-t", type, "-o", "ro,nosuid,nodev,noexec", type)
    end
    mount_cinc if %w[converge exec].include?(@operation)
  end

  def mount_cinc
    unless File.executable?(RUBY)
      raise "This helper has no Cinc runtime; use provisioner.command without seal_recipe, or build the Cinc helper"
    end

    raise "Missing Linux mount directory /opt" unless File.directory?("#{ROOT}/opt") && !File.symlink?("#{ROOT}/opt")

    runtime = "#{ROOT}#{CINC}"
    marker = "#{STAGING}/.cinc-mountpoint"
    if File.exist?(runtime) || File.symlink?(runtime)
      unless File.file?(marker) && File.directory?(runtime) && !File.symlink?(runtime)
        raise "Guest already contains #{CINC}"
      end
      Dir.rmdir(runtime)
    end
    FileUtils.touch(marker)
    Dir.mkdir(runtime)
    @runtime = runtime
    mount(runtime, "--bind", CINC)
    command("mount", "-o", "remount,bind,ro,nosuid,nodev", runtime)
  end

  def guest(*argv)
    command("setpriv", "--bounding-set=-sys_admin,-mknod", "chroot", ROOT, *argv)
  end

  def dispatch(args)
    case @operation
    when "execute"
      guest("/bin/sh", "-c", args.fetch(0))
    when "exec"
      guest(*args)
    when "converge"
      guest(RUBY, "/run/guest_cinc.rb", *args)
    when "upload"
      incoming, remote = args
      unless incoming&.match?(/\A\.upload-[^\/]+\z/) && remote&.start_with?("/")
        raise "Invalid upload path"
      end
      source = "#{RUNTIME}/#{incoming}"
      entries = Dir.children("#{STAGING}/#{incoming}")
      if entries.one? && !File.directory?("#{STAGING}/#{incoming}/#{entries.first}") && !remote.end_with?("/")
        guest("mkdir", "-p", "--", File.dirname(remote))
        guest("cp", "-a", "--", "#{source}/#{entries.first}", remote)
      else
        guest("mkdir", "-p", "--", remote)
        guest("cp", "-a", "--", "#{source}/.", remote)
      end
    else
      raise "Unknown helper operation: #{@operation}"
    end
  end

  def cleanup
    ok = !@staging_owner || system("chown", "-hRP", "--", @staging_owner, STAGING)
    ok = remove_cinc_mountpoint && ok if @runtime && !@mounts.include?(@runtime)
    @mounts.reverse_each do |target|
      if system("umount", target)
        ok = remove_cinc_mountpoint && ok if target == @runtime
      else
        ok = false
      end
    end
    raise "Image cleanup failed" unless ok
  end

  def remove_cinc_mountpoint
    Dir.rmdir(@runtime)
    FileUtils.rm_f("#{STAGING}/.cinc-mountpoint")
    true
  rescue SystemCallError => e
    warn e.message
    false
  end
end

ENV["LC_ALL"] = "C"
%w[HUP INT TERM].each { |signal| Signal.trap(signal) { raise SignalException, signal } }
begin
  operation, partition = ARGV.shift(2)
  layout = ARGV.first == "--mounts" ? JSON.parse(ARGV.shift(2).last) : {}
  ImageHelper.new(operation, partition, layout).run(ARGV)
rescue StandardError => e
  warn e.message
  exit 1
end
