require "spec_helper"

RSpec.describe EcsDeploy::ServiceDeployment do
  let(:ecs_client) { Aws::ECS::Client.new(stub_responses: true, region: "us-east-1") }

  before do
    allow(Aws::ECS::Client).to receive(:new).and_return(ecs_client)
  end

  describe ".describe" do
    it "lists and describes in-flight deployments and logs lifecycle hook details" do
      ecs_client.stub_responses(:list_service_deployments, service_deployments: [
        { service_deployment_arn: "arn:aws:ecs:::service-deployment/abc" },
      ])
      ecs_client.stub_responses(:describe_service_deployments, service_deployments: [
        {
          service_deployment_arn: "arn:aws:ecs:::service-deployment/abc",
          status: "IN_PROGRESS",
          lifecycle_stage: "POST_TEST_TRAFFIC_SHIFT",
          lifecycle_hook_details: [
            {
              hook_id: "hook-1",
              target_type: "PAUSE",
              status: "PAUSED",
              expires_at: Time.now + 3600,
              timeout_action: "CONTINUE",
            },
          ],
        },
      ])

      logdev = StringIO.new
      EcsDeploy.instance_variable_set(:@logger, Logger.new(logdev))

      described_class.describe(
        services: [{ name: "svc1", cluster: "cluster1" }],
        regions: ["us-east-1"],
        default_cluster: "default-cluster",
      )

      log = logdev.string
      expect(log).to include("service_deployment_arn=arn:aws:ecs:::service-deployment/abc")
      expect(log).to include("hook_id=hook-1")
      expect(log).to include("status=PAUSED")
    end

    it "is a no-op when there are no in-flight deployments" do
      ecs_client.stub_responses(:list_service_deployments, service_deployments: [])

      expect {
        described_class.describe(
          services: [{ name: "svc1", cluster: "cluster1" }],
          regions: ["us-east-1"],
          default_cluster: "default-cluster",
        )
      }.not_to raise_error

      ops = ecs_client.api_requests.map { |r| r[:operation_name] }
      expect(ops).to include(:list_service_deployments)
      expect(ops).not_to include(:describe_service_deployments)
    end
  end

  describe ".invoke_lifecycle_hook" do
    before do
      ecs_client.stub_responses(:list_service_deployments, service_deployments: [
        { service_deployment_arn: "arn:aws:ecs:::service-deployment/abc" },
      ])
      ecs_client.stub_responses(:describe_service_deployments, service_deployments: [
        {
          service_deployment_arn: "arn:aws:ecs:::service-deployment/abc",
          lifecycle_hook_details: [{ hook_id: "hook-1" }, { hook_id: "hook-2" }],
        },
      ])
    end

    it "calls continue_service_deployment with the matching deployment arn and action" do
      described_class.invoke_lifecycle_hook(
        hook_id: "hook-2",
        action: "CONTINUE",
        services: [{ name: "svc1" }],
        regions: ["us-east-1"],
        default_cluster: "c",
      )

      call = ecs_client.api_requests.find { |r| r[:operation_name] == :continue_service_deployment }
      expect(call).not_to be_nil
      expect(call[:params]).to eq(
        service_deployment_arn: "arn:aws:ecs:::service-deployment/abc",
        hook_id: "hook-2",
        action: "CONTINUE",
      )
    end

    it "raises when the hook is not found" do
      expect {
        described_class.invoke_lifecycle_hook(
          hook_id: "missing",
          action: "ROLLBACK",
          services: [{ name: "svc1" }],
          regions: ["us-east-1"],
          default_cluster: "c",
        )
      }.to raise_error(EcsDeploy::ServiceDeployment::HookNotFoundError, /missing/)
    end
  end

  describe ".stop" do
    it "calls stop_service_deployment with the arn and stop_type when provided" do
      described_class.stop(
        service_deployment_arn: "arn:aws:ecs:::service-deployment/abc",
        region: "us-east-1",
        stop_type: "ABORT",
      )

      call = ecs_client.api_requests.find { |r| r[:operation_name] == :stop_service_deployment }
      expect(call[:params]).to eq(
        service_deployment_arn: "arn:aws:ecs:::service-deployment/abc",
        stop_type: "ABORT",
      )
    end

    it "omits stop_type when nil" do
      described_class.stop(
        service_deployment_arn: "arn:aws:ecs:::service-deployment/abc",
        region: "us-east-1",
      )

      call = ecs_client.api_requests.find { |r| r[:operation_name] == :stop_service_deployment }
      expect(call[:params]).to eq(service_deployment_arn: "arn:aws:ecs:::service-deployment/abc")
    end
  end

  describe ".latest" do
    def run
      described_class.latest(
        services: [{ name: "svc1", cluster: "cluster1" }],
        regions: ["us-east-1"],
        default_cluster: "default-cluster",
      )
    end

    it "returns the in-flight deployment as a JSON-ready hash" do
      started_at = Time.utc(2026, 12, 1, 10, 0, 0)
      ecs_client.stub_responses(:list_service_deployments, [
        { service_deployments: [{ service_deployment_arn: "arn:sd/running", created_at: Time.now }] },
      ])
      ecs_client.stub_responses(:describe_service_deployments, service_deployments: [
        {
          service_deployment_arn: "arn:sd/running",
          status: "ROLLBACK_IN_PROGRESS",
          started_at: started_at,
          deployment_circuit_breaker: { status: "TRIGGERED", failure_count: 3, threshold: 3 },
          rollback: { reason: "circuit breaker", service_revision_arn: "arn:rev/1" },
        },
      ])

      results = run

      list_reqs = ecs_client.api_requests.select { |r| r[:operation_name] == :list_service_deployments }
      expect(list_reqs.size).to eq(1)
      expect(list_reqs[0][:params][:status]).to include("IN_PROGRESS", "ROLLBACK_IN_PROGRESS")

      parsed = JSON.parse(JSON.generate(results))
      expect(parsed.size).to eq(1)
      expect(parsed[0]).to include("service" => "svc1", "cluster" => "cluster1", "region" => "us-east-1", "failed" => false)
      sd = parsed[0]["service_deployment"]
      expect(sd).to include("service_deployment_arn" => "arn:sd/running", "status" => "ROLLBACK_IN_PROGRESS", "started_at" => "2026-12-01T10:00:00Z")
      expect(sd["deployment_circuit_breaker"]).to eq("status" => "TRIGGERED", "failure_count" => 3, "threshold" => 3)
      expect(sd["rollback"]).to include("reason" => "circuit breaker", "service_revision_arn" => "arn:rev/1")
    end

    it "falls back to the most recent deployment across pages" do
      ecs_client.stub_responses(:list_service_deployments, [
        { service_deployments: [] },
        { service_deployments: [{ service_deployment_arn: "arn:sd/old", created_at: Time.now - 7200 }], next_token: "t" },
        { service_deployments: [{ service_deployment_arn: "arn:sd/latest", created_at: Time.now - 60 }] },
      ])
      ecs_client.stub_responses(:describe_service_deployments, ->(ctx) {
        { service_deployments: [{ service_deployment_arn: ctx.params[:service_deployment_arns][0], status: "SUCCESSFUL" }] }
      })

      results = run

      list_reqs = ecs_client.api_requests.select { |r| r[:operation_name] == :list_service_deployments }
      expect(list_reqs.size).to eq(3)
      expect(list_reqs[1][:params]).not_to have_key(:status)
      expect(list_reqs[2][:params][:next_token]).to eq("t")
      expect(results[0][:service_deployment][:service_deployment_arn]).to eq("arn:sd/latest")
    end

    it "returns a nil service_deployment when the service has no deployments" do
      ecs_client.stub_responses(:list_service_deployments, service_deployments: [])

      expect(run).to eq([{ service: "svc1", cluster: "cluster1", region: "us-east-1", failed: false, service_deployment: nil }])
    end

    it "marks rolled back or stopped deployments as failed" do
      %w[ROLLBACK_SUCCESSFUL ROLLBACK_FAILED STOPPED].each do |status|
        ecs_client.stub_responses(:list_service_deployments, service_deployments: [{ service_deployment_arn: "arn:sd/1", created_at: Time.now }])
        ecs_client.stub_responses(:describe_service_deployments, service_deployments: [{ service_deployment_arn: "arn:sd/1", status: status }])
        expect(run[0][:failed]).to be(true), status
      end
    end
  end

  describe ".raise_if_failed" do
    def result(status, failed:)
      { service: "svc1", cluster: "cluster1", region: "us-east-1", failed: failed,
        service_deployment: { service_deployment_arn: "arn:sd/1", status: status } }
    end

    it "raises DeploymentFailedError when a deployment was rolled back" do
      expect { described_class.raise_if_failed([result("ROLLBACK_SUCCESSFUL", failed: true)]) }
        .to raise_error(EcsDeploy::Service::DeploymentFailedError, /status=ROLLBACK_SUCCESSFUL/) { |e|
          expect(e).not_to be_a(EcsDeploy::Service::RollbackFailedError)
        }
    end

    it "raises RollbackFailedError when a rollback failed" do
      expect {
        described_class.raise_if_failed([result("ROLLBACK_SUCCESSFUL", failed: true), result("ROLLBACK_FAILED", failed: true)])
      }.to raise_error(EcsDeploy::Service::RollbackFailedError)
    end

    it "does nothing when nothing failed" do
      expect {
        described_class.raise_if_failed([result("IN_PROGRESS", failed: false), { service: "svc2", failed: false, service_deployment: nil }])
      }.not_to raise_error
    end
  end
end
