require 'ecs_deploy'
require 'ecs_deploy/instance_fluctuation_manager'
require "json"

namespace :ecs do
  task :configure do
    EcsDeploy.configure do |c|
      c.log_level = fetch(:ecs_log_level) if fetch(:ecs_log_level)
      c.deploy_wait_timeout = fetch(:ecs_deploy_wait_timeout) if fetch(:ecs_deploy_wait_timeout)
      c.ecs_service_role = fetch(:ecs_service_role) if fetch(:ecs_service_role)
      c.default_region = Array(fetch(:ecs_region))[0] if fetch(:ecs_region)
      c.ecs_wait_until_services_stable_max_attempts = fetch(:ecs_wait_until_services_stable_max_attempts) if fetch(:ecs_wait_until_services_stable_max_attempts)
      c.ecs_wait_until_services_stable_delay = fetch(:ecs_wait_until_services_stable_delay) if fetch(:ecs_wait_until_services_stable_delay)
      c.ecs_client_params = fetch(:ecs_client_params) if fetch(:ecs_client_params)
      c.docker_buildx_env = fetch(:ecs_docker_buildx_env) if fetch(:ecs_docker_buildx_env)
    end

    if ENV["TARGET_CLUSTER"]
      set :target_cluster, ENV["TARGET_CLUSTER"].split(",").map(&:strip)
    end
    if ENV["TARGET_TASK_DEFINITION"]
      set :target_task_definition, ENV["TARGET_TASK_DEFINITION"].split(",").map(&:strip)
    end
  end

  task register_task_definition: [:configure] do
    if fetch(:ecs_tasks)
      regions = Array(fetch(:ecs_region))
      regions = [EcsDeploy.config.default_region] if regions.empty?
      ecs_registered_tasks = {}
      regions.each do |region|
        ecs_registered_tasks[region] = {}
        fetch(:ecs_tasks).each do |t|
          task_definition = EcsDeploy::TaskDefinition.new(
            region: region,
            task_definition_name: t[:name],
            use_digest: t[:use_digest],
            docker_buildx_env: t[:docker_buildx_env],
            container_definitions: t[:container_definitions],
            task_role_arn: t[:task_role_arn],
            execution_role_arn: t[:execution_role_arn],
            volumes: t[:volumes],
            network_mode: t[:network_mode],
            placement_constraints: t[:placement_constraints],
            requires_compatibilities: t[:requires_compatibilities],
            cpu: t[:cpu],
            memory: t[:memory],
            tags: t[:tags],
            runtime_platform: t[:runtime_platform],
          )
          result = task_definition.register
          ecs_registered_tasks[region][t[:name]] = result
        end
      end

      set :ecs_registered_tasks, ecs_registered_tasks
    end
  end

  task deploy_scheduled_task: [:configure, :register_task_definition] do
    if fetch(:ecs_scheduled_tasks)
      regions = Array(fetch(:ecs_region))
      regions = [EcsDeploy.config.default_region] if regions.empty?
      regions.each do |r|
        fetch(:ecs_scheduled_tasks).each do |t|
          scheduled_task = EcsDeploy::ScheduledTask.new(
            region: r,
            cluster: t[:cluster] || fetch(:ecs_default_cluster),
            rule_name: t[:rule_name],
            schedule_expression: t[:schedule_expression],
            enabled: t[:enabled] != false,
            description: t[:description],
            target_id: t[:target_id],
            task_definition_name: t[:task_definition_name],
            network_configuration: t[:network_configuration],
            launch_type: t[:launch_type],
            platform_version: t[:platform_version],
            group: t[:group],
            revision: t[:revision],
            task_count: t[:task_count],
            role_arn: t[:role_arn],
            container_overrides: t[:container_overrides],
          )
          scheduled_task.deploy
        end
      end
    end
  end

  task deploy: [:configure, :register_task_definition] do
    if fetch(:ecs_services)
      regions = Array(fetch(:ecs_region))
      regions = [EcsDeploy.config.default_region] if regions.empty?
      regions.each do |r|
        services = fetch(:ecs_services).map do |service|
          if fetch(:target_cluster) && fetch(:target_cluster).size > 0
            next unless fetch(:target_cluster).include?(service[:cluster])
          end
          if fetch(:target_task_definition) && fetch(:target_task_definition).size > 0
            next unless fetch(:target_task_definition).include?(service[:task_definition_name])
          end

          service_options = service.dup
          service_options[:service_name] = service_options.delete(:name) if service_options.key?(:name)
          service_options[:cluster] ||= fetch(:ecs_default_cluster)
          service_options[:region] = r

          s = EcsDeploy::Service.new(**service_options)
          s.deploy
          s
        end.compact
        EcsDeploy::Service.wait_all_running(services)
      end
    end
  end

  desc "Describe in-flight ECS service deployments for services in :ecs_services"
  task describe_deployment: [:configure] do
    if fetch(:ecs_services)
      regions = Array(fetch(:ecs_region))
      regions = [EcsDeploy.config.default_region] if regions.empty?
      EcsDeploy::ServiceDeployment.describe(
        services: fetch(:ecs_services),
        regions: regions,
        default_cluster: fetch(:ecs_default_cluster),
      )
    end
  end

  desc "Print the in-progress (or, if none, the most recent) ECS service deployment of each service in :ecs_services as JSON (FAIL_ON_ERROR=1: fail if it was rolled back or stopped)"
  task latest_deployment: [:configure] do
    if fetch(:ecs_services)
      regions = Array(fetch(:ecs_region))
      regions = [EcsDeploy.config.default_region] if regions.empty?
      results = EcsDeploy::ServiceDeployment.latest(
        services: fetch(:ecs_services),
        regions: regions,
        default_cluster: fetch(:ecs_default_cluster),
      )
      $stdout.puts JSON.pretty_generate(results)
      if %w[1 true yes].include?(ENV["FAIL_ON_ERROR"].to_s.downcase)
        EcsDeploy::ServiceDeployment.raise_if_failed(results)
      end
    end
  end

  desc "Continue an ECS service deployment paused at a lifecycle hook"
  task :continue_deployment, [:hook_id] => [:configure] do |_t, args|
    raise "hook_id is required: cap ... ecs:continue_deployment[hook_id]" unless args[:hook_id]
    regions = Array(fetch(:ecs_region))
    regions = [EcsDeploy.config.default_region] if regions.empty?
    EcsDeploy::ServiceDeployment.invoke_lifecycle_hook(
      hook_id: args[:hook_id],
      action: "CONTINUE",
      services: fetch(:ecs_services),
      regions: regions,
      default_cluster: fetch(:ecs_default_cluster),
    )
  end

  desc "Roll back an ECS service deployment paused at a lifecycle hook"
  task :rollback_deployment, [:hook_id] => [:configure] do |_t, args|
    raise "hook_id is required: cap ... ecs:rollback_deployment[hook_id]" unless args[:hook_id]
    regions = Array(fetch(:ecs_region))
    regions = [EcsDeploy.config.default_region] if regions.empty?
    EcsDeploy::ServiceDeployment.invoke_lifecycle_hook(
      hook_id: args[:hook_id],
      action: "ROLLBACK",
      services: fetch(:ecs_services),
      regions: regions,
      default_cluster: fetch(:ecs_default_cluster),
    )
  end

  desc "Stop an in-progress ECS service deployment (STOP_TYPE env: ABORT or ROLLBACK)"
  task :stop_deployment, [:service_deployment_arn] => [:configure] do |_t, args|
    raise "service_deployment_arn is required: cap ... ecs:stop_deployment[arn]" unless args[:service_deployment_arn]
    region = Array(fetch(:ecs_region)).first || EcsDeploy.config.default_region
    EcsDeploy::ServiceDeployment.stop(
      service_deployment_arn: args[:service_deployment_arn],
      region: region,
      stop_type: ENV["STOP_TYPE"],
    )
  end

  task rollback: [:configure] do
    if fetch(:ecs_services)
      regions = Array(fetch(:ecs_region))
      regions = [EcsDeploy.config.default_region] if regions.empty?

      rollback_routes = {}
      regions.each do |r|
        services = fetch(:ecs_services).map do |service|
          if fetch(:target_cluster) && fetch(:target_cluster).size > 0
            next unless fetch(:target_cluster).include?(service[:cluster])
          end
          if fetch(:target_task_definition) && fetch(:target_task_definition).size > 0
            next unless fetch(:target_task_definition).include?(service[:task_definition_name])
          end

          task_definition_arns = EcsDeploy::TaskDefinition.new(
            region: r,
            task_definition_name: service[:task_definition_name] || service[:name],
          ).recent_task_definition_arns

          rollback_step = (ENV["STEP"] || 1).to_i

          current_task_definition_arn = EcsDeploy::Service.new(
            region: r,
            cluster: service[:cluster] || fetch(:ecs_default_cluster),
            service_name: service[:name],
          ).current_task_definition_arn

          unless (rollback_arn = rollback_routes[current_task_definition_arn])
            current_arn_index = task_definition_arns.index do |arn|
              arn == current_task_definition_arn
            end

            rollback_arn = task_definition_arns[current_arn_index + rollback_step]

            rollback_routes[current_task_definition_arn] = rollback_arn
          end

          EcsDeploy.logger.info "#{current_task_definition_arn} -> #{rollback_arn}"

          raise "Past task_definition_arns is empty" unless rollback_arn

          service_options = {
            region: r,
            cluster: service[:cluster] || fetch(:ecs_default_cluster),
            service_name: service[:name],
            task_definition_name: rollback_arn,
            load_balancers: service[:load_balancers],
            desired_count: service[:desired_count],
            launch_type: service[:launch_type],
            network_configuration: service[:network_configuration],
            health_check_grace_period_seconds: service[:health_check_grace_period_seconds],
          }
          service_options[:deployment_configuration] = service[:deployment_configuration] if service[:deployment_configuration]
          service_options[:placement_constraints] = service[:placement_constraints] if service[:placement_constraints]
          service_options[:placement_strategy] = service[:placement_strategy] if service[:placement_strategy]
          service_options[:capacity_provider_strategy] = service[:capacity_provider_strategy] if service[:capacity_provider_strategy]
          service_options[:tags] = service[:tags] if service.key?(:tags)
          s = EcsDeploy::Service.new(**service_options)
          s.deploy
          EcsDeploy::TaskDefinition.deregister(current_task_definition_arn, region: r)
          s
        end
        EcsDeploy::Service.wait_all_running(services)
      end
    end
  end

  task increase_instances_to_max_size: [:configure] do
    configs = fetch(:ecs_instance_fluctuation_manager_configs, [])
    unless configs.empty?
      regions = Array(fetch(:ecs_region))
      regions = [EcsDeploy.config.default_region] if regions.empty?
      regions.each do |region|
        configs.each do |config|
          logger = config.fetch(:logger, EcsDeploy.logger)
          m = EcsDeploy::InstanceFluctuationManager.new(
            region: config[:region] || region,
            cluster: config[:cluster] || fetch(:ecs_default_cluster),
            auto_scaling_group_name: config[:auto_scaling_group_name],
            desired_capacity: config[:desired_capacity],
            logger: logger
          )
          m.increase
        end
      end
    end
  end

  task terminate_redundant_instances: [:configure] do
    configs = fetch(:ecs_instance_fluctuation_manager_configs, [])
    unless configs.empty?
      regions = Array(fetch(:ecs_region))
      regions = [EcsDeploy.config.default_region] if regions.empty?
      regions.each do |region|
        configs.each do |config|
          logger = config.fetch(:logger, EcsDeploy.logger)
          m = EcsDeploy::InstanceFluctuationManager.new(
            region: config[:region] || region,
            cluster: config[:cluster] || fetch(:ecs_default_cluster),
            auto_scaling_group_name: config[:auto_scaling_group_name],
            desired_capacity: config[:desired_capacity],
            logger: logger
          )
          m.decrease
        end
      end
    end
  end
end
