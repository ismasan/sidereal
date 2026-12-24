# frozen_string_literal: true

class TodoPage < Sidereal::Page
  path '/'

  # What the form in the page can change. The page's live updates use the
  # current values, and the URL follows them.
  query_schema do
    filter? :q, String
    filter :show, Sidereal::Types::String.options(%w[all open done]).default('all')
  end

  # Without this, a new filter would re-render the whole page, and empty the feed.
  on Query do |_query|
    browser.patch_elements TodoList.new(TodoPage.search(params))
  end

  # Re-render the list when a todo is added
  on AddTodo do |_evt|
    browser.patch_elements TodoList.new(TodoPage.search(params))
  end

  on Notify do |cmd|
    browser.patch_elements ActivityItem.new(cmd), mode: 'append', selector: '#feed'
  end

  on RemoveTodo do |_evt|
    browser.patch_elements TodoList.new(TodoPage.search(params))
  end

  def self.load(params, _ctx)
    new(todos: search(params))
  end

  def self.search(params)
    TODOS.values.select do |todo|
      (params[:show] == 'all' || todo.done == (params[:show] == 'done')) &&
        todo.title.downcase.include?(params[:q].to_s.downcase)
    end
  end

  class ActivityItem < Sidereal::Components::BaseComponent
    def initialize(notification)
      @notification = notification
    end

    def view_template
      div(class: 'feed-item') do
        span(class: 'datetime') { @notification.created_at.iso8601 }
        span(class: 'message') { @notification.payload.message }
      end
    end
  end

  class TodoList < Sidereal::Components::BaseComponent
    def initialize(todos)
      @todos = todos
    end

    def view_template
      div id: 'todos' do
        command AddTodo, class: 'add-form' do |f|
          div(class: 'add-form__row') do
            f.text_field :title, placeholder: 'What needs to be done?'
            button(type: :submit) { 'Add' }
          end
        end

        if @todos.any?
          div(class: 'todo-count') do
            span { "#{@todos.size} #{@todos.size == 1 ? 'item' : 'items'}" }
          end
          ul(class: 'todo-list') do
            @todos.each do |todo|
              li(class: todo.done ? 'todo-item todo-item--done' : 'todo-item') do
                span(class: 'todo-item__title') { todo.title }
                unless todo.done
                  command RemoveTodo, class: 'todo-item__remove', key: todo.todo_id do |f|
                    f.payload_fields(todo_id: todo.todo_id)
                    button(type: :submit, class: 'btn-remove', title: 'Mark as done') { "\u2713" }
                  end
                end
              end
            end
          end
        else
          div(class: 'empty-state') do
            p { 'No todos to show.' }
            p { 'Add one above, or change the filters.' }
          end
        end
      end
    end
  end

  def initialize(todos: [])
    @todos = todos
  end

  def view_template
    div(id: 'todos-page') do
      header(class: 'header') do
        h1 { 'Todos' }
      end

      div(class: 'columns') do
        main(id: 'col-main', class: 'col-main') do
          query on: %w[input change], class: 'filter-form' do |f|
            f.text_field :q, placeholder: 'Search', aria_label: 'Search', autocomplete: 'off'
            f.select_field :show, [%w[All all], %w[Open open], %w[Done done]], aria_label: 'Show'
          end
          render TodoList.new(@todos)
        end

        aside(class: 'col-sidebar') do
          h2 { 'Activity' }
          div(id: 'feed', class: 'feed') do
          end
        end
      end
    end
  end
end

