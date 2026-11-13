# The clinic's address, once the app is installed. The same rules as app.drdinu.ro's
# (deploy/edge/Caddyfile in the repo), with the app on the loopback.
{$DOMAIN} {
	encode gzip {
		match {
			header Content-Type application/json*
			header Content-Type text/*
		}
	}

	request_body {
		max_size 8GB
	}

	@sse path /api/jobs/*/stream /api/litreview/projects/*/jobs/stream
	reverse_proxy @sse 127.0.0.1:8000 {
		flush_interval -1
	}

	reverse_proxy 127.0.0.1:8000
}
