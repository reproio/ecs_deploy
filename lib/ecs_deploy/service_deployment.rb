require "time"

module EcsDeploy
  module ServiceDeployment
    IN_FLIGHT_STATUSES = %w[IN_PROGRESS PENDING].freeze
    DESCRIBE_STATUSES = %w[IN_PROGRESS PENDING STOPPED].freeze
    FAILED_STATUSES = %w[ROLLBACK_SUCCESSFUL ROLLBACK_FAILED STOPPED].freeze

    class HookNotFoundError < StandardError; end

    module_function

    def describe(services:, regions:, default_cluster:)
      each_target(services: services, regions: regions, default_cluster: default_cluster) do |client, cluster, svc|
        deployments = list_deployments(client, cluster, svc[:name], statuses: DESCRIBE_STATUSES)
        next if deployments.empty?
        deployments.each { |d| log_deployment(d) }
      end
    end

    # Returns, for each service and region, the in-flight service deployment,
    # or the most recent one when nothing is in flight, as a JSON-ready Hash:
    #   { service:, cluster:, region:, failed:, service_deployment: {...} or nil }
    # `failed` is true when the deployment ended in one of FAILED_STATUSES;
    # in-flight deployments are never failed.
    def latest(services:, regions:, default_cluster:)
      results = []
      each_target(services: services, regions: regions, default_cluster: default_cluster) do |client, cluster, svc, region|
        d = latest_deployment(client, cluster, svc[:name])
        results << {
          service: svc[:name],
          cluster: cluster,
          region: region,
          failed: d ? FAILED_STATUSES.include?(d.status) : false,
          service_deployment: d && json_ready(d.to_h),
        }
      end
      results
    end

    # Raises DeploymentFailedError (RollbackFailedError if any rollback failed)
    # when a result of .latest is failed.
    def raise_if_failed(results)
      failed = results.select { |r| r[:failed] }
      return if failed.empty?

      messages = failed.map do |r|
        d = r[:service_deployment]
        "[#{r[:service]}] [#{r[:cluster]}] [#{r[:region]}] status=#{d[:status]} (#{d[:service_deployment_arn]})"
      end
      rollback_failed = failed.any? { |r| r[:service_deployment][:status] == "ROLLBACK_FAILED" }
      klass = rollback_failed ? EcsDeploy::Service::RollbackFailedError : EcsDeploy::Service::DeploymentFailedError
      raise klass, "latest service deployment failed: #{messages.join("; ")}"
    end

    def latest_deployment(client, cluster, service_name)
      briefs = list_all_briefs(client, cluster, service_name, statuses: EcsDeploy::Service::SERVICE_DEPLOYMENT_IN_FLIGHT_STATUSES)
      briefs = list_all_briefs(client, cluster, service_name) if briefs.empty?
      latest = briefs.max_by { |b| b.created_at || Time.at(0) }
      return nil unless latest
      client.describe_service_deployments(service_deployment_arns: [latest.service_deployment_arn]).service_deployments.first
    end

    def list_all_briefs(client, cluster, service_name, statuses: nil)
      params = { cluster: cluster, service: service_name, max_results: 100 }
      params[:status] = statuses if statuses
      briefs = []
      loop do
        resp = client.list_service_deployments(params)
        briefs.concat(resp.service_deployments)
        break unless resp.next_token
        params[:next_token] = resp.next_token
      end
      briefs
    end

    # Converts Time values (which JSON would render with Time#to_s) to ISO 8601.
    def json_ready(value)
      case value
      when Hash then value.transform_values { |v| json_ready(v) }
      when Array then value.map { |v| json_ready(v) }
      when Time then value.utc.iso8601
      else value
      end
    end

    def invoke_lifecycle_hook(hook_id:, action:, services:, regions:, default_cluster:)
      found = false
      each_target(services: services, regions: regions, default_cluster: default_cluster) do |client, cluster, svc|
        deployments = list_deployments(client, cluster, svc[:name], statuses: IN_FLIGHT_STATUSES)
        deployments.each do |d|
          next unless Array(d.lifecycle_hook_details).any? { |h| h.hook_id == hook_id }
          client.continue_service_deployment(
            service_deployment_arn: d.service_deployment_arn,
            hook_id: hook_id,
            action: action,
          )
          EcsDeploy.logger.info "#{action.downcase}d lifecycle_hook=#{hook_id} service_deployment_arn=#{d.service_deployment_arn}"
          found = true
        end
      end
      raise HookNotFoundError, "Lifecycle hook #{hook_id} not found in any in-progress service deployment" unless found
    end

    def stop(service_deployment_arn:, region:, stop_type: nil)
      client = Aws::ECS::Client.new(EcsDeploy.config.ecs_client_params.merge(region: region))
      params = { service_deployment_arn: service_deployment_arn }
      params[:stop_type] = stop_type if stop_type
      client.stop_service_deployment(params)
      EcsDeploy.logger.info "stopped service_deployment_arn=#{service_deployment_arn}#{stop_type ? " stop_type=#{stop_type}" : ""}"
    end

    def each_target(services:, regions:, default_cluster:)
      services.each do |svc|
        cluster = svc[:cluster] || default_cluster
        regions.each do |r|
          client = Aws::ECS::Client.new(EcsDeploy.config.ecs_client_params.merge(region: r))
          yield client, cluster, svc, r
        end
      end
    end

    def list_deployments(client, cluster, service_name, statuses:)
      arns = client.list_service_deployments(
        cluster: cluster,
        service: service_name,
        status: statuses,
      ).service_deployments.map(&:service_deployment_arn)
      return [] if arns.empty?
      client.describe_service_deployments(service_deployment_arns: arns).service_deployments
    end

    def log_deployment(d)
      EcsDeploy.logger.info "service_deployment_arn=#{d.service_deployment_arn} status=#{d.status} lifecycle_stage=#{d.lifecycle_stage}"
      Array(d.lifecycle_hook_details).each do |hook|
        EcsDeploy.logger.info "  hook_id=#{hook.hook_id} target=#{hook.target_type} status=#{hook.status} expires_at=#{hook.expires_at} timeout_action=#{hook.timeout_action}"
      end
    end
  end
end
