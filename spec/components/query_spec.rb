# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Sidereal::Components::Query do
  let(:options) { { on: 'input' } }
  let(:fields) do
    proc do |f|
      f.text_field :q, placeholder: 'Search'
      f.date_field :from
      f.select_field :sort, %w[name price]
      f.check_box :sold
    end
  end
  let(:page_class) do
    options, fields = self.options, self.fields
    form = Class.new(Sidereal::Components::BaseComponent) do
      define_method(:view_template) { query(**options, &fields) }
    end
    Class.new(Sidereal::Page) do
      path '/shops/:id/search'
      query_schema do
        attribute :account, Sidereal::Types::Integer
        attribute? :tags, Sidereal::Types::Array[String]
        filter? :q, String
        filter? :from, Sidereal::Types::Date.nullable
        filter :sort, Sidereal::Types::String.default('name')
        filter? :sold, Sidereal::Types::Boolean
      end
      define_singleton_method(:load) { |_params, _ctx| new }
      # At some depth, as a page's forms often are.
      define_method(:view_template) { div { render form.new } }
    end
  end
  let(:params) { { id: 'a/b', account: 7, tags: %w[x y], q: '"tea"', from: Date.new(2026, 1, 2), sort: 'price', sold: true } }
  let(:context) do
    Struct.new(:request) { def url(path, *) = "http://test.host/app#{path}" }.new(Rack::Request.new('router.params' => {}))
  end

  def cid = "#{page_class.query_class.type.gsub(/[^\w-]/, '_')}-query"

  # Rendered after another form changed the filters, unless told otherwise.
  def render(form: 'other-form') = page_class.load_for(params, context, form:).call(context:)

  def inputs(html) = html.scan(/<(?:input|option|select)[^>]*>/)

  it 'renders the current filters in fields named after them, with the ids errors are sent to' do
    html = render

    expect(html).to include(%(<div id="#{cid}-q-wrapper" class="command-field">), %(<span id="#{cid}-q-errors"))
    expect(inputs(html)).to include(
      %(<input value="&quot;tea&quot;" placeholder="Search" id="#{cid}-q" type="text" name="q">),
      %(<input value="2026-01-02" id="#{cid}-from" type="date" name="from">),
      %(<select id="#{cid}-sort" name="sort">),
      '<option value="price" selected>',
      %(<input checked id="#{cid}-sold" type="checkbox" value="1" name="sold">)
    )
  end

  it "is a GET form for the page, which keeps the page's other params" do
    html = render

    expect(html).to include('action="http://test.host/app/shops/a%2Fb/search" method="get"')
    hidden = inputs(html).grep(/type="hidden"/).map { |tag| tag.scan(/(?:name|value)="([^"]*)"/).flatten }
    expect(hidden).to eq([%w[account 7], %w[tags[] x], %w[tags[] y]])
  end

  it 'sends the filters on submit, and after a pause in the events it is given' do
    form = render[/<form.*?(?=<input)/m]

    expect(form).to include('data-on:submit="$_query_url ?', 'data-on:input__debounce.250ms="$_query_url &&')
    expect(form).to include('data-indicator:fetching')
    expect(form).to include("'Sidereal-Query-Form': '#{cid}'")
    expect(form).not_to match(/ on=| key=/)
  end

  it 'leaves its fields and errors as the browser has them, unless another form changed the filters' do
    [render(form: nil), render(form: cid)].each do |html|
      expect(inputs(html).filter_map { |tag| tag[/data-preserve-attr="(\w+)"/, 1] }).to eq(%w[value value selected selected checked])
      expect(html.scan('class="command-field" data-preserve-attr="class"').size).to eq(4)
      expect(html.scan('class="command-field__errors" data-ignore-morph').size).to eq(4)
    end
    expect(render(form: 'other-form')).not_to match(/data-preserve-attr|data-ignore-morph/)
  end

  context 'with a debounce' do
    let(:options) { { on: 'input', debounce: } }

    { 100 => 'data-on:input__debounce.100ms="', 0 => 'data-on:input="' }.each do |ms, attribute|
      context "of #{ms}" do
        let(:debounce) { ms }

        it 'waits that long after an input event' do
          expect(render).to include(attribute)
          expect(render).not_to include(' debounce=')
        end
      end
    end

    context "that isn't a number" do
      let(:debounce) { 'soon' }

      it('raises') { expect { render }.to raise_error(ArgumentError) }
    end
  end

  context 'with a key' do
    let(:options) { { key: 'top bar', class: 'search' } }

    it 'derives its ids from it, and passes other attributes on' do
      html = render

      expect(html).to include(%(id="#{cid.delete_suffix('query')}top_bar-q"))
      expect(html[/<form[^>]*>/]).to include('class="search"')
      expect(html).not_to include('data-on:input')
    end
  end

  describe 'an unchecked box' do
    let(:fields) { proc { |f| f.check_box :sold } }
    let(:params) { { id: '1', account: 7, sort: 'name' } }

    it 'sends nothing for an optional filter, so sending the form leaves it unset' do
      expect(inputs(render).grep(/name="sold"/).size).to eq(1)
      expect(page_class.resolve_query(params, {}).value.sold).to be_nil
    end

    it 'sends 0 for a required filter, which would get its default otherwise' do
      page_class.query_schema { filter :sold, Sidereal::Types::Boolean.default(true) }

      expect(render).to include('<input type="hidden" name="sold" value="0">')
    end
  end

  context 'with a field for something other than a filter' do
    let(:fields) { proc { |f| f.text_field :account } }

    it 'raises' do
      expect { render }.to raise_error(ArgumentError, /:account isn't a filter of .*Its filters: q, from, sort, sold/)
    end
  end

  it "shows the request's params on a page a route renders itself" do
    context.request.env['router.params'] = { 'id' => '1', 'account' => '2', 'q' => 'cup' }

    html = page_class.new.call(context:)

    expect(html).to include('value="cup"', '/shops/1/search"')
  end

  it 'raises outside a page, or in one without filters' do
    form = Class.new(Sidereal::Components::BaseComponent) { def view_template = query { |f| f.text_field :q } }
    plain = Class.new(Sidereal::Page) { path '/plain'; define_method(:view_template) { render form.new } }

    expect { form.new.call(context:) }.to raise_error(ArgumentError, /needs a page with filters/)
    expect { plain.new.call(context:) }.to raise_error(ArgumentError, /needs a page with filters/)
  end
end
