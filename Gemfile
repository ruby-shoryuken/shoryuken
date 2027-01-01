source 'https://rubygems.org'

# Specify your gem's dependencies in shoryuken.gemspec
gemspec

group :test do
  gem 'activejob'
  gem 'simplecov'
  gem 'warning'
end

group :development do
  # byebug is a C extension: it cannot be installed on JRuby.
  gem 'pry-byebug', platforms: %i[ruby windows]
end
