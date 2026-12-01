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

    # Logs the in-flight service deployment of each service, or the most recent
    # one when nothing is in flight.
    # With fail_on_error, raises DeploymentFailedError (or RollbackFailedError)
    # when a shown deployment ended in one of FAILED_STATUSES. In-flight
    # deployments are not treated as errors.
    def describe_latest(services:, regions:, default_cluster:, fail_on_error: false)
      failed = []
      each_target(services: services, regions: regions, default_cluster: default_cluster) do |client, cluster, svc|
        d = latest_deployment(client, cluster, svc[:name])
        if d
          log_deployment_detail(d, service_name: svc[:name], cluster: cluster)
          failed << [svc[:name], cluster, d] if FAILED_STATUSES.include?(d.status)
        else
          EcsDeploy.logger.info "no service deployment found for [#{svc[:name]}] [#{cluster}]"
        end
      end
      return if !fail_on_error || failed.empty?

      messages = failed.map { |name, cluster, d| "[#{name}] [#{cluster}] status=#{d.status} (#{d.service_deployment_arn})" }
      klass = failed.any? { |*, d| d.status == "ROLLBACK_FAILED" } ? EcsDeploy::Service::RollbackFailedError : EcsDeploy::Service::DeploymentFailedError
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

    def log_deployment_detail(d, service_name:, cluster:)
      logger = EcsDeploy.logger
      logger.info "[#{service_name}] [#{cluster}] service_deployment_arn=#{d.service_deployment_arn}"
      logger.info "  status=#{d.status}#{d.status_reason ? " reason=#{d.status_reason}" : ""}#{d.lifecycle_stage ? " lifecycle_stage=#{d.lifecycle_stage}" : ""}"
      logger.info "  created_at=#{d.created_at} started_at=#{d.started_at} finished_at=#{d.finished_at} stopped_at=#{d.stopped_at}"
      if (t = d.target_service_revision)
        logger.info "  target_revision=#{t.arn} running=#{t.running_task_count} pending=#{t.pending_task_count} requested=#{t.requested_task_count}"
      end
      Array(d.source_service_revisions).each do |s|
        logger.info "  source_revision=#{s.arn} running=#{s.running_task_count} pending=#{s.pending_task_count} requested=#{s.requested_task_count}"
      end
      if (cb = d.deployment_circuit_breaker)
        logger.info "  circuit_breaker status=#{cb.status} failure_count=#{cb.failure_count} threshold=#{cb.threshold}"
      end
      if (a = d.alarms)
        logger.info "  alarms status=#{a.status} triggered=#{Array(a.triggered_alarm_names).join(",")}"
      end
      if (r = d.rollback)
        logger.info "  rollback started_at=#{r.started_at} revision=#{r.service_revision_arn} reason=#{r.reason}"
      end
      Array(d.lifecycle_hook_details).each do |hook|
        logger.info "  hook_id=#{hook.hook_id} target=#{hook.target_type} status=#{hook.status} expires_at=#{hook.expires_at} timeout_action=#{hook.timeout_action}"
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
          yield client, cluster, svc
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
