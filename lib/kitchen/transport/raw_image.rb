# frozen_string_literal: true

require "kitchen/raw_image/version"
require "kitchen/transport/base"
require "fileutils"
require "tmpdir"

module Kitchen
  module Transport
    class RawImage < Kitchen::Transport::Base
      kitchen_transport_api_version 1
      plugin_version Kitchen::RawImage::VERSION

      def connection(state, &block)
        Connection.new({ driver: instance.driver, state: state, logger: logger }, &block)
      end

      class Connection < Kitchen::Transport::Base::Connection
        def execute(command)
          return if command.nil?

          with_image { |directory| run(directory, "execute", command) }
        end

        def upload(locals, remote)
          raise TransportFailed, "Upload destination must be an absolute path" unless remote.to_s.start_with?("/")

          with_image do |directory|
            staging = File.join(directory, "staging")
            Dir.mktmpdir(".upload-", staging) do |incoming|
              Array(locals).each { |local| FileUtils.cp_r(local, incoming, preserve: true) }
              run(directory, "upload", File.basename(incoming), remote)
            end
          end
        end

        private

        def with_image
          driver = options.fetch(:driver)
          driver.with_instance_lifecycle { yield driver.work_directory(options.fetch(:state)) }
        rescue ActionFailed, SystemCallError => e
          raise TransportFailed, e.message
        end

        def run(directory, operation, *arguments)
          result = options.fetch(:driver).helper.run(directory, operation, *arguments)
          raise TransportFailed.new("Image helper #{operation} failed (#{result})", result.exitstatus) unless result.success?
        end
      end
    end
  end
end
