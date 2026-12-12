.PHONY: check test lint

check: lint test

lint:
	bundle exec rubocop

test:
	bundle exec rake test
	cd browser && node --test scrub.test.mjs
