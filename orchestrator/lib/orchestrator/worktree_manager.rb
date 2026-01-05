# frozen_string_literal: true

require "open3"
require "shellwords"

module Orchestrator
  # Manages git worktrees for parallel orchestration instances
  # Each instance gets its own worktree with an isolated branch
  class WorktreeManager
    attr_reader :main_workspace, :logger

    def initialize(main_workspace:, logger: nil)
      @main_workspace = main_workspace
      @logger = logger || Orchestrator.logger
      validate_git_repo!
    end

    # Create a new worktree for an instance
    # @param instance_id [String] Unique instance identifier
    # @param base_branch [String] Branch to base the worktree on (default: current branch)
    # @return [String] Path to the new worktree
    def create_worktree(instance_id, base_branch: nil)
      base_branch ||= current_branch
      worktree_path = worktree_path_for(instance_id)
      branch_name = branch_name_for(instance_id)

      if worktree_exists?(instance_id)
        logger.info("Worktree already exists: #{worktree_path}")
        return worktree_path
      end

      # Ensure parent directory exists
      FileUtils.mkdir_p(File.dirname(worktree_path))

      # Create new branch and worktree
      cmd = "git worktree add -b #{branch_name} #{worktree_path} #{base_branch}"
      run_git_command(cmd)

      logger.ok("Created worktree: #{worktree_path}")
      logger.detail("  Branch: #{branch_name}")
      logger.detail("  Based on: #{base_branch}")

      worktree_path
    end

    # Remove a worktree and optionally its branch
    # @param instance_id [String] Instance identifier
    # @param delete_branch [Boolean] Also delete the branch (default: false, keeps for history)
    def remove_worktree(instance_id, delete_branch: false)
      worktree_path = worktree_path_for(instance_id)
      branch_name = branch_name_for(instance_id)

      unless worktree_exists?(instance_id)
        logger.warn("Worktree does not exist: #{worktree_path}")
        return
      end

      # Remove worktree
      run_git_command("git worktree remove #{worktree_path} --force")
      logger.ok("Removed worktree: #{worktree_path}")

      # Prune stale worktree references
      run_git_command("git worktree prune")

      # Optionally delete the branch
      if delete_branch
        begin
          run_git_command("git branch -D #{branch_name}")
          logger.ok("Deleted branch: #{branch_name}")
        rescue Error => e
          logger.warn("Could not delete branch #{branch_name}: #{e.message}")
        end
      end
    end

    # List all worktrees
    # @return [Array<Hash>] List of worktree info hashes
    def list_worktrees
      output = run_git_command("git worktree list --porcelain")
      parse_worktree_list(output)
    end

    # Check if worktree exists for instance
    # @param instance_id [String] Instance identifier
    # @return [Boolean]
    def worktree_exists?(instance_id)
      path = worktree_path_for(instance_id)
      Dir.exist?(path) && list_worktrees.any? { |wt| wt[:path] == path }
    end

    # Get worktree path for an instance
    # @param instance_id [String] Instance identifier
    # @return [String] Full path to the worktree directory
    def worktree_path_for(instance_id)
      workspace_dir = File.dirname(@main_workspace)
      workspace_name = File.basename(@main_workspace)
      File.join(workspace_dir, "#{workspace_name}-#{instance_id}")
    end

    # Get branch name for an instance
    # @param instance_id [String] Instance identifier
    # @return [String] Branch name
    def branch_name_for(instance_id)
      "instance-#{instance_id}"
    end

    # Finalize a worktree: commit changes, remove worktree, checkout branch in main repo with changes unstaged
    # This consolidates the worktree back into the main repo as a regular branch
    # @param instance_id [String] Instance identifier
    # @param commit_message [String] Commit message for the changes (default: auto-generated)
    # @return [String] The branch name that was created
    def finalize_worktree(instance_id, commit_message: nil)
      worktree_path = worktree_path_for(instance_id)
      branch_name = branch_name_for(instance_id)

      unless worktree_exists?(instance_id)
        raise Error, "Worktree does not exist: #{worktree_path}"
      end

      commit_message ||= "Orchestrator changes for #{instance_id}"

      # Step 1: Commit all changes in the worktree
      logger.info("Committing changes in worktree...")
      Dir.chdir(worktree_path) do
        # Check if there are any changes to commit
        status_output, = Open3.capture2e("git status --porcelain")
        if status_output.strip.empty?
          logger.info("No changes to commit in worktree")
        else
          run_git_command_in("git add -A", worktree_path)
          run_git_command_in("git commit -m #{Shellwords.escape(commit_message)}", worktree_path)
          logger.ok("Committed changes in worktree")
        end
      end

      # Step 2: Remove the worktree (keeps the branch)
      logger.info("Removing worktree...")
      run_git_command("git worktree remove #{worktree_path} --force")
      run_git_command("git worktree prune")
      logger.ok("Removed worktree: #{worktree_path}")

      # Step 3: Checkout the branch in main repo
      logger.info("Checking out branch in main repo...")
      run_git_command("git checkout #{branch_name}")
      logger.ok("Checked out branch: #{branch_name}")

      # Step 4: Reset to unstage changes (keeps files, removes commit)
      logger.info("Resetting commit to unstage changes...")
      run_git_command("git reset HEAD~1")
      logger.ok("Changes are now unstaged - ready for review and selective commit")

      branch_name
    end

    # Rename instance branch to a semantic name
    # @param instance_id [String] Instance identifier
    # @param semantic_suffix [String] Semantic description (e.g., "add-cancancan-auth")
    # @return [String] The new branch name
    def rename_branch(instance_id, semantic_suffix)
      old_branch = branch_name_for(instance_id)
      # Sanitize the semantic suffix for git branch naming
      sanitized = semantic_suffix.downcase
                                 .gsub(/[^a-z0-9\-_]/, "-") # Replace invalid chars with dash
                                 .gsub(/-+/, "-")           # Collapse multiple dashes
                                 .gsub(/^-|-$/, "")         # Remove leading/trailing dashes
                                 .slice(0, 50)              # Limit length

      new_branch = "#{instance_id}-#{sanitized}"

      Dir.chdir(@main_workspace) do
        # Check if we're on the branch we're renaming
        current = run_git_command("git rev-parse --abbrev-ref HEAD").strip

        if current == old_branch
          # Rename current branch
          run_git_command("git branch -m #{new_branch}")
        else
          # Rename a different branch
          run_git_command("git branch -m #{old_branch} #{new_branch}")
        end
      end

      logger.ok("Renamed branch: #{old_branch} → #{new_branch}")
      new_branch
    rescue Error => e
      logger.warn("Could not rename branch: #{e.message}")
      old_branch
    end

    # Generate a semantic name from the goal text
    # @param goal [String] The goal text
    # @return [String] A sanitized semantic branch suffix
    def self.semantic_name_from_goal(goal)
      return "changes" if goal.nil? || goal.strip.empty?

      # Take first line, extract key words
      first_line = goal.lines.first&.strip || goal.strip

      # Remove common filler words
      words = first_line.downcase
                        .gsub(/[^a-z0-9\s]/, " ")
                        .split
                        .reject { |w| %w[implement add create update delete remove the a an on for to with using and or each every all].include?(w) }
                        .take(4)
                        .join("-")

      words.empty? ? "changes" : words
    end

    # Merge instance branch to target branch (usually main)
    # @param instance_id [String] Instance identifier
    # @param target_branch [String] Branch to merge into (default: main)
    # @param squash [Boolean] Whether to squash commits (default: false)
    def merge_to_branch(instance_id, target_branch: "main", squash: false)
      branch_name = branch_name_for(instance_id)

      Dir.chdir(@main_workspace) do
        # Checkout target branch
        run_git_command("git checkout #{target_branch}")

        if squash
          run_git_command("git merge --squash #{branch_name}")
          logger.info("Squash merged #{branch_name} to #{target_branch}")
          logger.info("Run 'git commit' to complete the merge")
        else
          run_git_command("git merge #{branch_name} --no-ff -m 'Merge #{branch_name}'")
          logger.ok("Merged #{branch_name} to #{target_branch}")
        end
      end
    end

    # Get current branch name
    # @return [String] Current branch name
    def current_branch
      run_git_command("git rev-parse --abbrev-ref HEAD").strip
    end

    # Get commit count for an instance branch (commits ahead of base)
    # @param instance_id [String] Instance identifier
    # @param base_branch [String] Base branch to compare against
    # @return [Integer] Number of commits
    def commit_count(instance_id, base_branch: "main")
      branch_name = branch_name_for(instance_id)
      output = run_git_command("git rev-list --count #{base_branch}..#{branch_name}")
      output.strip.to_i
    rescue Error
      0
    end

    private

    def validate_git_repo!
      git_dir = File.join(@main_workspace, ".git")
      # .git can be a directory (regular repo) or a file (worktree)
      unless File.exist?(git_dir)
        raise Error, "Not a git repository: #{@main_workspace}"
      end
    end

    def run_git_command(cmd)
      run_git_command_in(cmd, @main_workspace)
    end

    def run_git_command_in(cmd, dir)
      output, status = Open3.capture2e(cmd, chdir: dir)
      unless status.success?
        raise Error, "Git command failed: #{cmd}\n#{output}"
      end
      output
    end

    def parse_worktree_list(output)
      worktrees = []
      current = {}

      output.each_line do |line|
        line = line.strip
        if line.start_with?("worktree ")
          current[:path] = line.sub("worktree ", "")
        elsif line.start_with?("HEAD ")
          current[:head] = line.sub("HEAD ", "")
        elsif line.start_with?("branch ")
          current[:branch] = line.sub("branch refs/heads/", "")
        elsif line == "bare"
          current[:bare] = true
        elsif line == "detached"
          current[:detached] = true
        elsif line.empty? && current.any?
          worktrees << current
          current = {}
        end
      end

      # Don't forget the last entry
      worktrees << current if current.any?
      worktrees
    end
  end
end
