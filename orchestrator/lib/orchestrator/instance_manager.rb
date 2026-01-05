# frozen_string_literal: true

require "json"
require "fileutils"

module Orchestrator
  # Manages orchestrator instance lifecycle
  # Handles creating, tracking, and cleaning up instances
  class InstanceManager
    INSTANCES_FILE = "instances.json"

    attr_reader :base_dir, :logger, :worktree_manager

    def initialize(base_dir: nil, main_workspace: nil, logger: nil)
      @base_dir = base_dir || File.expand_path("..", Orchestrator.root)
      @logger = logger || Orchestrator.logger
      @instances_file = File.join(@base_dir, INSTANCES_FILE)

      # Main workspace is needed for worktree operations
      main_workspace ||= File.join(@base_dir, "workspace/mortgages")
      @worktree_manager = WorktreeManager.new(main_workspace: main_workspace, logger: @logger)
    end

    # Generate a unique instance ID based on timestamp
    # @return [String] Instance ID in format "inst-YYYYMMDD-HHMMSS"
    def generate_instance_id
      "inst-#{Time.now.strftime('%Y%m%d-%H%M%S')}"
    end

    # Create a new instance with worktree and directories
    # @param instance_id [String] Optional instance ID (auto-generated if nil)
    # @param base_branch [String] Branch to base worktree on (default: main)
    # @return [String] The instance ID
    def create_instance(instance_id: nil, base_branch: "main")
      instance_id ||= generate_instance_id

      if instance_exists?(instance_id)
        raise Error, "Instance #{instance_id} already exists"
      end

      @logger.info("Creating instance: #{instance_id}")

      # Create worktree
      worktree_path = @worktree_manager.create_worktree(instance_id, base_branch: base_branch)

      # Create instance-specific directories
      memory_dir = File.join(@base_dir, "memory", instance_id)
      logs_dir = File.join(@base_dir, "logs", instance_id)
      FileUtils.mkdir_p(memory_dir)
      FileUtils.mkdir_p(logs_dir)

      # Register instance
      register_instance(instance_id, worktree_path: worktree_path)

      @logger.ok("Instance created: #{instance_id}")
      @logger.detail("  Worktree: #{worktree_path}")
      @logger.detail("  Memory: #{memory_dir}")
      @logger.detail("  Logs: #{logs_dir}")

      instance_id
    end

    # Get existing instance or create new one
    # @param instance_id [String] Instance ID to resume, or nil to create new
    # @param base_branch [String] Branch to base worktree on (default: main)
    # @return [String] The instance ID
    def get_or_create_instance(instance_id: nil, base_branch: "main")
      if instance_id && instance_exists?(instance_id)
        @logger.info("Resuming instance: #{instance_id}")
        instance_id
      else
        create_instance(instance_id: instance_id, base_branch: base_branch)
      end
    end

    # Check if instance exists
    # @param instance_id [String] Instance ID
    # @return [Boolean]
    def instance_exists?(instance_id)
      data = load_instances
      data["instances"].key?(instance_id)
    end

    # Get instance data
    # @param instance_id [String] Instance ID
    # @return [Hash, nil] Instance data or nil if not found
    def get_instance(instance_id)
      data = load_instances
      data["instances"][instance_id]
    end

    # Get worktree path for an instance
    # @param instance_id [String] Instance ID
    # @return [String] Worktree path
    def worktree_path_for(instance_id)
      instance = get_instance(instance_id)
      instance&.dig("worktree_path") || @worktree_manager.worktree_path_for(instance_id)
    end

    # List all instances
    # @return [Array<Hash>] List of instance info
    def list_instances
      data = load_instances
      data["instances"].map do |id, info|
        {
          id: id,
          status: info["status"],
          created_at: info["created_at"],
          updated_at: info["updated_at"],
          worktree_path: info["worktree_path"],
          branch: @worktree_manager.branch_name_for(id)
        }
      end
    end

    # Update instance status
    # @param instance_id [String] Instance ID
    # @param status [String] New status
    # @param metadata [Hash] Additional metadata to store
    def update_status(instance_id, status, metadata = {})
      data = load_instances

      unless data["instances"].key?(instance_id)
        raise Error, "Instance #{instance_id} not found"
      end

      data["instances"][instance_id]["status"] = status
      data["instances"][instance_id]["updated_at"] = Time.now.iso8601
      data["instances"][instance_id].merge!(metadata.transform_keys(&:to_s))

      save_instances(data)
    end

    # Remove an instance and clean up resources
    # @param instance_id [String] Instance ID
    # @param delete_branch [Boolean] Also delete the git branch (default: false)
    def remove_instance(instance_id, delete_branch: false)
      unless instance_exists?(instance_id)
        raise Error, "Instance #{instance_id} not found"
      end

      @logger.info("Removing instance: #{instance_id}")

      # Remove worktree
      if @worktree_manager.worktree_exists?(instance_id)
        @worktree_manager.remove_worktree(instance_id, delete_branch: delete_branch)
      end

      # Remove instance directories
      memory_dir = File.join(@base_dir, "memory", instance_id)
      logs_dir = File.join(@base_dir, "logs", instance_id)
      FileUtils.rm_rf(memory_dir)
      FileUtils.rm_rf(logs_dir)

      # Unregister instance
      unregister_instance(instance_id)

      @logger.ok("Instance removed: #{instance_id}")
    end

    # Finalize instance: commit changes, remove worktree, checkout branch in main repo with changes unstaged
    # @param instance_id [String] Instance ID
    # @param commit_message [String] Commit message (optional)
    # @return [String] The branch name
    def finalize_instance(instance_id, commit_message: nil, semantic_name: nil)
      unless instance_exists?(instance_id)
        raise Error, "Instance #{instance_id} not found"
      end

      @logger.info("Finalizing instance: #{instance_id}")

      # Read goal before deleting memory directory (for semantic branch name)
      if semantic_name.nil?
        goal_file = File.join(@base_dir, "goal.txt")
        if File.exist?(goal_file)
          goal = File.read(goal_file)
          semantic_name = WorktreeManager.semantic_name_from_goal(goal)
        end
      end

      # Use worktree manager to finalize
      branch_name = @worktree_manager.finalize_worktree(instance_id, commit_message: commit_message)

      # Rename branch to semantic name
      if semantic_name && !semantic_name.empty?
        branch_name = @worktree_manager.rename_branch(instance_id, semantic_name)
      end

      # Remove instance directories (memory and logs)
      memory_dir = File.join(@base_dir, "memory", instance_id)
      logs_dir = File.join(@base_dir, "logs", instance_id)
      FileUtils.rm_rf(memory_dir)
      FileUtils.rm_rf(logs_dir)
      @logger.detail("Cleaned up instance directories")

      # Unregister the instance since the worktree is gone
      unregister_instance(instance_id)

      branch_name
    end

    # Merge instance branch to target branch
    # @param instance_id [String] Instance ID
    # @param target_branch [String] Target branch (default: main)
    # @param squash [Boolean] Squash commits (default: false)
    def merge_instance(instance_id, target_branch: "main", squash: false)
      unless instance_exists?(instance_id)
        raise Error, "Instance #{instance_id} not found"
      end

      @worktree_manager.merge_to_branch(instance_id, target_branch: target_branch, squash: squash)
      update_status(instance_id, "merged", merged_to: target_branch, merged_at: Time.now.iso8601)
    end

    # Get summary of all instances
    # @return [Hash] Summary with counts by status
    def summary
      instances = list_instances
      {
        total: instances.count,
        by_status: instances.group_by { |i| i[:status] }.transform_values(&:count)
      }
    end

    private

    def register_instance(instance_id, worktree_path:)
      data = load_instances

      data["instances"][instance_id] = {
        "status" => "created",
        "created_at" => Time.now.iso8601,
        "updated_at" => Time.now.iso8601,
        "worktree_path" => worktree_path
      }

      save_instances(data)
    end

    def unregister_instance(instance_id)
      data = load_instances
      data["instances"].delete(instance_id)
      save_instances(data)
    end

    def load_instances
      return { "instances" => {} } unless File.exist?(@instances_file)

      JSON.parse(File.read(@instances_file))
    rescue JSON::ParserError
      { "instances" => {} }
    end

    def save_instances(data)
      data["updated_at"] = Time.now.iso8601
      File.write(@instances_file, JSON.pretty_generate(data))
    end
  end
end
