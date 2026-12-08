# frozen_string_literal: true

module Lupa
  # Rewrites each raw edge's `dst` to a real node name using the strategy its
  # rel declares (see Rel). Edges that can't be resolved are dropped.
  class Resolver
    # @param nodes [Array<Node>] every node in the repo, unique by name
    # @param accessors [Array<(String, String, String, Boolean)>] [accessor, raw target, owner, singular]
    # @param method_defs [Array<(String, String)>] [owner, instance method]
    # @param mixins [Array<(String, String, Array<String>)>] [owner, raw module, nesting]
    def initialize(nodes, accessors, method_defs = [], mixins = [])
      @consts = ConstIndex.new(nodes)
      @accessors = AccessorIndex.new(accessors, consts)
      @method_defs = method_defs
      @mixins = mixins
    end

    # @param edges [Array<Edge>] raw edges
    # @return [Array<Edge>] resolved, de-duplicated edges
    def call(edges)
      hierarchy = Hierarchy.new(edges, consts)
      @method_index = MethodIndex.new(method_defs, mixins, hierarchy, consts)
      edges.filter_map { |edge| resolve(edge, hierarchy.scopes(edge.nesting)) }.uniq
    end

    # Rails' `compute_type` looks an association target up by the owner's
    # *name* ("Shop::Widget" tries Shop::Widget::X, Shop::X, X), not by the
    # lexical scope of the file that declares it.
    # @return [Array<String>] owner's namespaces, innermost first
    def self.owner_nesting(owner)
      parts = owner.split("::")
      parts.size.downto(1).map { |n| parts.first(n).join("::") }
    end

    private

    attr_reader :consts, :accessors, :method_defs, :mixins, :method_index

    # @param scopes [Array<String>] where dst is looked up (see Hierarchy#scopes)
    def resolve(edge, scopes)
      target = send(Rel.resolution(edge.rel), edge, scopes)
      return edge.with(dst: target, nesting: []) if target

      plain_invoke(edge, scopes) if edge.rel == "persists"
    end

    # `create` or `update` on a repo class that is not a model is that class's
    # own method, so it reads as any other class method would.
    def plain_invoke(edge, scopes)
      target = constant(edge, scopes)
      edge.with(rel: "invokes", dst: target, nesting: []) if target && !consts.model?(target)
    end

    def marker(edge, _scopes)
      edge.dst
    end

    def constant(edge, scopes)
      consts.resolve(edge.dst, scopes)
    end

    def superclass(edge, scopes)
      consts.resolve(edge.dst, scopes, defining: edge.src)
    end

    def association(edge, _scopes)
      consts.resolve(edge.dst, Resolver.owner_nesting(edge.src))
    end

    # Rails builds the full controller name from the route's modules, so a
    # short-name match would point at a controller Rails never reaches.
    def route(edge, _scopes)
      consts.resolve("::#{edge.dst}")
    end

    # A model constant first, else the unique association target; kept only
    # when it lands on a model, so `SomeService.create` never leaks in.
    def model(edge, scopes)
      target = constant(edge, scopes) || accessors.resolve(edge.dst)
      target if consts.model?(target)
    end

    # The one model a singular accessor returns, kept only when that model (or
    # what it includes or inherits) defines the method sent. A class sending to
    # itself through an accessor adds nothing a reader needs, so it is dropped.
    def message(edge, _scopes)
      target = accessors.resolve_record(edge.dst)
      target if consts.model?(target) && target != edge.src && method_index.defines?(target, edge.message)
    end
  end
end
