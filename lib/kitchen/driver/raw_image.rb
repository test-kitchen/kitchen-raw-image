# frozen_string_literal: true

require "kitchen/raw_image/version"
require "kitchen/driver/base"
require_relative "../raw_image/helper"
require_relative "../raw_image/workspace"

module Kitchen
  module Driver
    class RawImage < Kitchen::Driver::Base
      kitchen_driver_api_version 2
      plugin_version Kitchen::RawImage::VERSION

      default_config :source, nil
      default_config :source_sha256, nil
      default_config :root_partition, nil
      default_config :mounts, {}
      default_config :helper_image, nil
      default_config :helper_platform, "linux/arm64"
      default_config :export, nil
      default_config :seal_recipe, nil

      def with_instance_lifecycle(&block)
        workspace.synchronize(&block)
      end

      def create(state)
        with_instance_lifecycle do
          super
          source = local_path(config[:source], "source")
          if state[:raw_image_id]
            work_directory(state)
          else
            workspace.create(state, source, config[:source_sha256]) do |directory|
              run_helper(directory, helper.mounts.empty? ? "inspect" : "prepare")
              state[:raw_image_partition] = helper.root_partition
              state[:raw_image_mounts] = helper.mounts
              state[:raw_image_helper] = config[:helper_image]
              state[:raw_image_platform] = helper.platform
            end
          end
        end
      end

      def destroy(state)
        with_instance_lifecycle do
          workspace.destroy(state)
          state.delete(:raw_image_partition)
          state.delete(:raw_image_mounts)
          state.delete(:raw_image_helper)
          state.delete(:raw_image_platform)
        end
      end

      def package(state)
        with_instance_lifecycle do
          directory = work_directory(state)
          unless workspace.converged?(directory) && !state[:last_error] && %w[converge setup verify].include?(state[:last_action])
            raise ActionFailed, "Run a successful converge before packaging"
          end

          destination = local_path(config[:export], "export")
          exported = workspace.export(directory, destination, state.fetch(:raw_image_source)) do
            if config[:seal_recipe]
              seal_image(directory)
            else
              run_helper(directory, "inspect")
            end
          end
          info("Exported #{exported}")
        end
      end

      def converge_image(state, &block)
        with_instance_lifecycle { workspace.with_image_changes(work_directory(state), &block) }
      end

      def work_directory(state)
        source = File.realpath(local_path(config[:source], "source"))
        unless source == state[:raw_image_source] && config[:source_sha256].to_s.downcase == state[:raw_image_sha256]
          raise ActionFailed, "Source path or checksum differs from the verified input; destroy and create the instance"
        end

        unless state[:raw_image_partition] == helper.root_partition
          raise ActionFailed, "Root partition does not match the created instance"
        end

        unless state.fetch(:raw_image_mounts, {}).transform_keys(&:to_s) == helper.mounts &&
            state.fetch(:raw_image_platform, "linux/arm64") == helper.platform
          raise ActionFailed, "Mounts or helper platform differ from the created instance; destroy and create the instance"
        end

        unless state[:raw_image_helper] == config[:helper_image]
          raise ActionFailed, "Helper image does not match the created instance"
        end

        workspace.directory(state)
      end

      def helper
        @helper ||= Kitchen::RawImage::Helper.new(config[:helper_image], config[:root_partition],
          mounts: config[:mounts], platform: config[:helper_platform])
      end

      def run_helper(directory, operation, *arguments)
        result = helper.run(directory, operation, *arguments)
        raise ActionFailed, "Image helper #{operation} failed (#{result})" unless result.success?
      rescue SystemCallError => e
        raise ActionFailed, e.message
      end

      private

      def seal_image(directory)
        seal = local_path(config[:seal_recipe], "seal_recipe")
        FileUtils.copy_file(seal, File.join(directory, "staging", "seal.rb"))
        workspace.with_image_changes(directory) do
          run_helper(directory, "exec", "/opt/cinc/embedded/bin/ruby", "/run/kitchen/seal.rb")
          run_helper(directory, "inspect")
        end
      end

      def workspace
        @workspace ||= Kitchen::RawImage::Workspace.new(config[:kitchen_root], instance.name)
      end

      def local_path(value, setting)
        raise ActionFailed, "Set the #{setting} path" unless value.is_a?(String) && !value.empty?

        File.expand_path(value, config[:kitchen_root])
      end
    end
  end
end
