# frozen_string_literal: true

RSpec.describe Lupa::Extractor do
  subject(:result) { described_class.call(root: FIXTURE_REPO) }

  def edges(src: nil, rel: nil, dst: nil)
    result.edges.select do |e|
      (src.nil? || e.src == src) && (rel.nil? || e.rel == rel) && (dst.nil? || e.dst == dst)
    end
  end

  def node(name)
    result.nodes.find { |n| n.name == name }
  end

  describe "nodes" do
    it "records each defined class/module with an inferred kind" do
      kinds = %w[ThingsController DoThing NotifyJob Thing Trackable].to_h { |name| [name, node(name).kind] }
      expect(kinds).to eq("ThingsController" => "controller", "DoThing" => "interactor", "NotifyJob" => "job",
                          "Thing" => "model", "Trackable" => "concern")
    end

    it "captures the defining file and line" do
      thing = node("Thing")
      expect(thing.file).to eq("app/models/thing.rb")
      expect(thing.line).to eq(3)
    end

    it "locates a class at its own file, not a nested file that reopens it" do
      expect(node("Assemble").file).to eq("app/interactors/assemble.rb")
    end

    # app/interactors/thing/configurator.rb opens `class Thing` just to nest
    # something under it, and sorts before app/models/thing.rb. The autoloader
    # would load Thing from the model, so that is the definition that counts.
    it "prefers the definition the autoloader would load over one that only reopens it" do
      expect([node("Thing").kind, node("Thing").file]).to eq(["model", "app/models/thing.rb"])
    end

    it "still records the class nested inside the reopening file" do
      expect(node("Thing::Configurator").kind).to eq("interactor")
    end

    it "namespaces nested constants" do
      expect(node("A::Dup")).not_to be_nil
      expect(node("Foo::DoThing").kind).to eq("interactor")
    end
  end

  describe "edges" do
    it "records Const.call as a `calls` edge" do
      expect(edges(src: "ThingsController", rel: "calls", dst: "DoThing")).not_to be_empty
    end

    it "records the file each edge was found in, even for a reopened class" do
      expect(edges(src: "Assemble", rel: "calls").map { |e| [e.file, e.line] })
        .to eq([["app/interactors/assemble/step.rb", 6]])
      expect(edges(src: "Assemble", rel: "organizes").map(&:file).uniq).to eq(["app/interactors/assemble.rb"])
    end

    it "records perform_later as an `enqueues` edge" do
      expect(edges(src: "ThingsController", rel: "enqueues", dst: "NotifyJob")).not_to be_empty
    end

    it "records organizer steps as `organizes` edges, one per step" do
      steps = edges(src: "Assemble", rel: "organizes").map(&:dst)
      expect(steps).to contain_exactly("DoThing", "DoOther")
    end

    it "records associations resolved by Rails naming convention" do
      assoc = edges(src: "Thing", rel: "association").map(&:dst)
      expect(assoc).to contain_exactly("Widget", "Owner")
    end

    it "singularizes irregular collection names and keeps singular names intact" do
      assoc = edges(src: "Shipment", rel: "association").map(&:dst)
      expect(assoc).to contain_exactly("Delivery", "Address", "Status", "Address")
    end

    it "honors an explicit class_name: over the naming convention" do
      # belongs_to :main_widget, class_name: "Widget" -> Widget, never "MainWidget".
      expect(edges(src: "Owner", rel: "association", dst: "Widget")).not_to be_empty
      expect(edges(src: "Owner", dst: "MainWidget")).to be_empty
    end

    it "resolves a self-referential class_name:" do
      expect(edges(src: "Owner", rel: "association", dst: "Owner")).not_to be_empty
    end

    it "drops a polymorphic association rather than guessing a target" do
      expect(edges(src: "Owner", dst: "Subject")).to be_empty
    end

    it "records concern includes" do
      expect(edges(src: "Thing", rel: "includes", dst: "Trackable")).not_to be_empty
    end

    it "records inheritance when the superclass is defined in the repo" do
      expect(edges(src: "ThingsController", rel: "inherits", dst: "ApplicationController")).not_to be_empty
      expect(edges(src: "NotifyJob", rel: "inherits", dst: "ApplicationJob")).not_to be_empty
    end

    it "records a non-noisy class-method call on a repo constant as `invokes`" do
      expect(edges(src: "DoThing", rel: "invokes", dst: "Widget")).not_to be_empty
    end

    it "does not record noisy ActiveRecord methods as `invokes`" do
      expect(edges(src: "DoThing", rel: "invokes", dst: "Thing")).to be_empty
    end

    it "drops an `invokes` whose receiver is not defined in the repo" do
      expect(edges(src: "DoThing", dst: "External::Api")).to be_empty
    end

    it "records constantize/safe_constantize as a `dispatches` marker keyed on the receiver" do
      dispatched = edges(src: "DoThing", rel: "dispatches").map(&:dst)
      expect(dispatched).to contain_exactly("handler_class")
    end

    it "records a mailer deliver_later/deliver_now as an `emails` edge to the mailer" do
      lines = edges(src: "DoThing", rel: "emails", dst: "NotifyMailer").map(&:line)
      expect(lines.size).to eq(2) # one deliver_later, one deliver_now
    end

    it "suppresses the redundant `invokes` for a delivered mailer action" do
      expect(edges(src: "DoThing", rel: "invokes", dst: "NotifyMailer")).to be_empty
    end

    it "drops a deliver whose receiver chain has no constant root" do
      expect(edges(src: "DoThing", rel: "emails").map(&:dst)).to all(eq("NotifyMailer"))
    end
  end

  describe "callbacks" do
    it "records a lifecycle callback's symbol target as a `triggers` marker" do
      expect(edges(src: "Thing", rel: "triggers").map(&:dst)).to include("notify_owner")
    end

    it "records one `triggers` edge per symbol when several are given" do
      expect(edges(src: "Thing", rel: "triggers").map(&:dst)).to include("normalize", "stamp")
    end

    it "keeps the symbol target verbatim — a method name, never resolved as a node" do
      expect(edges(src: "Thing", rel: "triggers", dst: "notify_owner")).not_to be_empty
      expect(node("notify_owner")).to be_nil
    end

    it "ignores the if:/unless: option, recording only the callback method" do
      triggered = edges(src: "Thing", rel: "triggers").map(&:dst)
      expect(triggered).to include("recount")
      expect(triggered).not_to include("changed?")
    end

    it "drops a block-form callback that names no method symbol" do
      expect(edges(src: "Thing", rel: "triggers").map(&:dst)).not_to include("cleanup")
    end
  end

  describe "persists" do
    it "resolves an association-proxy write to the association's target model" do
      # context.owner.widgets.create! -> `widgets` uniquely names Widget.
      expect(edges(src: "DoThing", rel: "persists", dst: "Widget")).not_to be_empty
    end

    it "resolves a class-level write on a model constant" do
      # both the assoc-proxy create and the constant Widget.create! land on Widget.
      lines = edges(src: "DoThing", rel: "persists", dst: "Widget").map(&:line)
      expect(lines.size).to eq(2)
    end

    it "drops a write through an ambiguous association name" do
      # `gizmos` maps to both Widget and Owner across the app -> not resolvable.
      expect(edges(src: "DoThing", rel: "persists", dst: "Owner")).to be_empty
    end

    it "does not record a read (where/find) on an association proxy as a write" do
      expect(edges(src: "DoThing", rel: "persists").map(&:dst)).to all(eq("Widget"))
    end

    it "resolves a write through an irregular-plural association accessor" do
      expect(edges(src: "ShipIt", rel: "persists", dst: "Delivery")).not_to be_empty
    end

    it "records a fresh instance's call, invoke and write against its own class" do
      expect(edges(src: "BuildsThings").map { |e| [e.rel, e.dst] })
        .to contain_exactly(%w[calls ShipIt], %w[invokes ShipIt], %w[persists Thing], %w[invokes ShipIt])
    end

    # Every lookalike in the fixtures must drop: a method Devise or a column
    # provides, a class method by that name, an unknown scope, a collection, a
    # module the model extends, and a bare local.
    it "records a sends only through a singular accessor onto a model defining the method" do
      expect(edges(rel: "sends").map { |e| [e.src, e.dst, e.message] })
        .to contain_exactly(%w[ThingsController Owner lock_out!], %w[Label Thing track!])
    end

    # A write only survives if its target is a model, so a reopened class typed
    # from the wrong file loses every write to it.
    it "records a write to a model another file reopens" do
      expect(edges(src: "Thing::Configurator", rel: "persists", dst: "Thing")).not_to be_empty
    end

    it "records a write verb on a repo class that is not a model as a plain invokes" do
      expect(edges(src: "DoThing", rel: "persists", dst: "NotifyJob")).to be_empty
      expect(edges(src: "DoThing", rel: "invokes", dst: "NotifyJob")).not_to be_empty
    end

    it "resolves a write through an accessor a gem generates" do
      # current_owner.update -> Owner, because `devise_for :owners` maps the scope.
      expect(edges(src: "ThingsController", rel: "persists", dst: "Owner")).not_to be_empty
    end

    it "drops a write through an accessor no gem declares" do
      # current_ghost looks the same, but no scope generates it -> not guessed.
      expect(edges(src: "ThingsController", rel: "persists").map(&:dst)).to all(eq("Owner"))
    end
  end

  describe "authenticates" do
    it "resolves an auth filter to the model its scope authenticates" do
      expect(edges(src: "ThingsController", rel: "authenticates", dst: "Owner")).not_to be_empty
    end

    it "drops a filter whose scope no mount declares" do
      # authenticate_ghost! is shaped like the real thing -> still not guessed.
      expect(edges(src: "ThingsController", rel: "authenticates").map(&:dst)).to all(eq("Owner"))
    end

    it "does not read skip_before_action as a requirement" do
      expect(edges(src: "ApplicationController", rel: "authenticates")).to be_empty
    end
  end

  describe "routes" do
    it "records an explicit `to:` route as a `routes` edge to its controller" do
      srcs = edges(rel: "routes", dst: "ThingsController").map(&:src)
      expect(srcs).to include("GET /things #index", "POST /things/bulk #bulk")
    end

    it "resolves the hash-rocket (verb => target) form" do
      expect(edges(src: "GET /up #health", rel: "routes", dst: "ThingsController")).not_to be_empty
    end

    it "expands a devise_for mount into the real routes Devise generates" do
      expect(edges(rel: "routes", dst: "Patients::RegistrationsController").map(&:src)).to contain_exactly(
        "GET /patients/sign_up #new", "POST /patients #create", "GET /patients/edit #edit",
        "PATCH /patients #update", "PUT /patients #update", "DELETE /patients #destroy",
        "GET /patients/cancel #cancel"
      )
    end

    it "records no route for a mount that overrides no controller" do
      # `devise_for :owners` still declares the scope, but its routes point at
      # Devise's own controllers, which are not in the repo.
      expect(edges(rel: "routes").map(&:src).grep(%r{/owners})).to be_empty
    end

    it "maps a resource inside a namespace to the prefixed controller" do
      expect(edges(rel: "routes", dst: "Admin::WidgetsController")).not_to be_empty
    end

    it "prefixes the controller module from `scope module:`" do
      expect(edges(src: "PATCH /widgets/sync #sync", rel: "routes", dst: "Admin::WidgetsController")).not_to be_empty
    end

    it "treats a leading-slash `to:` as absolute, ignoring the module scope" do
      expect(edges(src: "GET /abs #abs", rel: "routes", dst: "ThingsController")).not_to be_empty
    end

    it "pluralizes a singular resource to name its controller" do
      expect(edges(src: "GET /thing #show", rel: "routes", dst: "ThingsController")).not_to be_empty
    end

    it "honors an explicit controller: override on a resource" do
      expect(edges(src: "GET /gadgets/:id #show", rel: "routes", dst: "ThingsController")).not_to be_empty
    end

    it "records the route itself as a node of kind route" do
      expect(node("GET /things #index").kind).to eq("route")
    end

    it "drops a route whose controller is not defined in the repo" do
      expect(edges(rel: "routes", dst: "External::ApiController")).to be_empty
    end
  end

  describe "resolution" do
    it "prefers an exact full-name match over an ambiguous short name" do
      # `DoThing` is also defined as Foo::DoThing, but the top-level call resolves
      # to the exact match, never to the namespaced one.
      targets = edges(src: "ThingsController", rel: "calls").map(&:dst)
      expect(targets).to include("DoThing")
      expect(targets).not_to include("Foo::DoThing")
    end

    it "binds a bare name in the enclosing namespace before the top level" do
      expect(edges(src: "Foo::Runner", rel: "calls").map(&:dst)).to include("Foo::DoThing")
    end

    it "resolves a root-anchored name at the top level" do
      expect(edges(src: "Foo::Runner", rel: "calls").map(&:dst)).to include("DoThing")
    end

    it "does not treat a compact definition's namespace as lexical scope" do
      expect(edges(src: "Foo::CompactRunner", rel: "calls").map(&:dst)).to eq(["DoThing"])
    end

    it "resolves an otherwise-ambiguous short name through lexical scope" do
      expect(edges(src: "A::UsesDup", rel: "calls").map(&:dst)).to eq(["A::Dup"])
    end

    it "resolves Pundit's `class Scope < Scope` through the policy's superclass" do
      expect(edges(src: "ThingPolicy::Scope", rel: "inherits").map(&:dst)).to eq(["ApplicationPolicy::Scope"])
    end

    it "drops a call whose constant is not defined in the repo" do
      expect(edges(src: "ThingsController", dst: "External::Api")).to be_empty
    end

    it "drops an ambiguous short name with no exact match" do
      # Caller references bare `Dup`, defined as both A::Dup and B::Dup.
      expect(edges(src: "Caller")).to be_empty
    end
  end

  describe "parsing" do
    let(:ruby_files) { Dir.glob(File.join(FIXTURE_REPO, "{app,config}", "**", "*.rb")) }

    it "parses each file exactly once" do
      allow(Prism).to receive(:parse).and_call_original
      result
      expect(Prism).to have_received(:parse).exactly(ruby_files.size).times
    end

    it "skips a file that fails to parse, and reports it" do
      expect(node("Broken")).to be_nil
      expect(result.skipped).to eq(["app/models/broken.rb"])
    end
  end
end
