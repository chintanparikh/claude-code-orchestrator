# frozen_string_literal: true

module Orchestrator
  # Dynamic layer definition for incremental features
  # Layer types are now determined by Claude based on the detected tech stack
  # This class no longer enforces specific layer types
  class LayerDefinition
    # LAYER_TYPES is now empty - layer types are dynamically determined by Claude
    # based on the detected tech stack. Any layer type is valid.
    LAYER_TYPES = {}.freeze

    # Check if a layer type is valid - now accepts ANY type
    # since Claude determines appropriate layer types for each tech stack
    def self.valid_type?(type)
      true
    end

    # Get info for a layer type - returns generic info for any type
    def self.layer_info(type)
      {
        name: type.to_s.split("_").map(&:capitalize).join(" "),
        description: "#{type} layer",
        file_patterns: [],
        operations: %i[create edit]
      }
    end

    attr_reader :layers

    def initialize
      @layers = []
    end

    # Add a layer to this definition
    # Now accepts any layer type - Claude determines appropriate types
    def add_layer(type:, files: [], description: nil, depends_on: [], operation: :create)
      layer_info = self.class.layer_info(type)

      @layers << Layer.new(
        type: type.to_sym,
        name: layer_info[:name],
        description: description || layer_info[:description],
        files: files,
        depends_on: depends_on,
        operation: operation
      )

      self
    end

    # Add a custom layer not in the standard types
    def add_custom_layer(name:, description:, files:, depends_on: [], operation: :create)
      @layers << Layer.new(
        type: :custom,
        name: name,
        description: description,
        files: files,
        depends_on: depends_on,
        operation: operation
      )

      self
    end

    # Get layers in execution order (respecting dependencies)
    def execution_order
      # Topological sort based on depends_on
      sorted = []
      visited = Set.new
      temp_visited = Set.new

      visit = lambda do |layer_idx|
        return if visited.include?(layer_idx)
        raise "Circular dependency detected" if temp_visited.include?(layer_idx)

        temp_visited.add(layer_idx)

        layer = @layers[layer_idx]
        layer.depends_on.each do |dep_idx|
          visit.call(dep_idx) if dep_idx < @layers.length
        end

        temp_visited.delete(layer_idx)
        visited.add(layer_idx)
        sorted << layer_idx
      end

      @layers.each_index { |i| visit.call(i) }
      sorted.map { |i| @layers[i] }
    end

    # Convert to hash for serialization
    def to_h
      {
        layers: @layers.map(&:to_h)
      }
    end

    # Create from hash (deserialization)
    def self.from_h(hash)
      definition = new
      hash[:layers]&.each do |layer_hash|
        definition.layers << Layer.from_h(layer_hash)
      end
      definition
    end

    # Create an empty definition - layers are now determined by Claude
    # based on the detected tech stack, not predefined here
    def self.greenfield
      new
    end

    # Layer data structure
    class Layer
      attr_accessor :type, :name, :description, :files, :depends_on, :operation

      def initialize(type:, name:, description:, files:, depends_on:, operation:)
        @type = type
        @name = name
        @description = description
        @files = files  # Specific files to create/edit
        @depends_on = depends_on  # Indices of dependent layers
        @operation = operation  # :create or :edit
      end

      def to_h
        {
          type: @type,
          name: @name,
          description: @description,
          files: @files,
          depends_on: @depends_on,
          operation: @operation
        }
      end

      def self.from_h(hash)
        new(
          type: hash[:type]&.to_sym,
          name: hash[:name],
          description: hash[:description],
          files: hash[:files] || [],
          depends_on: hash[:depends_on] || [],
          operation: (hash[:operation] || :create).to_sym
        )
      end

      def create?
        @operation == :create
      end

      def edit?
        @operation == :edit
      end
    end
  end
end
