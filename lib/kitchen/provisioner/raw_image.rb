# frozen_string_literal: true

require "fileutils"
require "json"
require "kitchen/raw_image/version"
require "kitchen/provisioner/base"

module Kitchen
  module Provisioner
    class RawImage < Kitchen::Provisioner::Base
      plugin_version Kitchen::RawImage::VERSION
      kitchen_provisioner_api_version 2
      default_config :data_path do |provisioner|
        provisioner.calculate_path("data")
      end
      expand_path_for :data_path
      default_config :run_list, []
      default_config :attributes, {}

      def call(state)
        driver = instance.driver
        driver.converge_image(state) do |directory|
          staging = File.join(directory, "staging")
          work = File.join(staging, "work")
          FileUtils.remove_entry_secure(work) if File.directory?(work)
          FileUtils.mkdir_p(File.join(work, "cache"))
          FileUtils.cp_r(config[:data_path], File.join(work, "data")) if config[:data_path]
          File.write(File.join(work, "client.rb"), client_config)
          File.write(File.join(work, "inputs.json"), JSON.generate(config[:attributes].merge("run_list" => Array(config[:run_list]))))
          instance.transport.connection(state) do |connection|
            config[:uploads].to_h.each { |local, remote| connection.upload(local.to_s, remote) }
          end
          driver.run_helper(directory, "converge", "-c", "/run/kitchen/work/client.rb", "-j", "/run/kitchen/work/inputs.json")
        end
      end

      private

      def client_config
        <<~CONFIG
          cookbook_path ['/run/kitchen/work/data/cookbooks']
          file_cache_path '/run/kitchen/work/cache'
          file_backup_path '/run/kitchen/work/cache/backup'
          checksum_path '/run/kitchen/work/cache/checksums'
          lockfile '/run/kitchen/work/cache/client.lock'
          client_key '/run/kitchen/work/cache/client.pem'
          validation_key '/run/kitchen/work/cache/validation.pem'
          local_mode true
          chef_license 'accept-no-persist'
        CONFIG
      end
    end
  end
end
