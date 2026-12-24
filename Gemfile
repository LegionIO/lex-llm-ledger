# frozen_string_literal: true

source 'https://rubygems.org'

gemspec

companions = File.expand_path('.ci-dependencies', __dir__)
data_path = File.directory?(companions) ? File.join(companions, 'legion-data') : File.expand_path('../../legion-data', __dir__)
gem 'legion-data', path: data_path, require: false if File.directory?(data_path) && File.file?(File.join(data_path, 'legion-data.gemspec'))

gem 'rubocop-legion', '~> 0.1', require: false
