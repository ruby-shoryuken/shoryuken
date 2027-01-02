source 'https://rubygems.org'

# Specify your gem's dependencies in shoryuken.gemspec
gemspec

group :test do
  gem 'activejob'
  # Coverage runs only on Ruby 4.1, so SimpleCov may drop support for older versions we test on
  gem 'simplecov', install_if: -> { RUBY_ENGINE == 'ruby' && RUBY_VERSION.start_with?('4.1.') }
  gem 'warning'
end

group :development do
  # byebug is a C extension: it cannot be installed on JRuby.
  gem 'pry-byebug', platforms: %i[ruby windows]
end
