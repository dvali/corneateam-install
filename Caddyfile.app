# The clinic's address, once the app is installed. The same rules as app.drdinu.ro's
# (deploy/edge/Caddyfile in the repo), with the app on the loopback.
#
# The visitor's address (15 Nov 2026). Behind Cloudflare, the connection Caddy sees
# is a Cloudflare edge, and that is what the app was told: Admin's signed-in
# extractors showed 162.158.x.x, and the sign-in throttle counted failures per edge
# — one person's mistyped attempts could lock out everyone routed through it.
# A connection *from* Cloudflare's published ranges is now believed about
# CF-Connecting-IP; any other connection is its own address, so a header sent
# straight to the server proves nothing. The app gets exactly that one address
# (`header_up` below, replacing any X-Forwarded-For the request carried), and
# uvicorn's --proxy-headers reads it. A server not behind Cloudflare never sees a
# connection from these ranges and is unaffected. The ranges are
# https://www.cloudflare.com/ips-v4 and ips-v6 as of that date; they rarely change.
#
# A running server gets this file with its next update (update.sh: caddy_sync), unless
# its caddy/Caddyfile was edited by hand.
{
	servers {
		trusted_proxies static 173.245.48.0/20 103.21.244.0/22 103.22.200.0/22 103.31.4.0/22 141.101.64.0/18 108.162.192.0/18 190.93.240.0/20 188.114.96.0/20 197.234.240.0/22 198.41.128.0/17 162.158.0.0/15 104.16.0.0/13 104.24.0.0/14 172.64.0.0/13 131.0.72.0/22 2400:cb00::/32 2606:4700::/32 2803:f800::/32 2405:b500::/32 2405:8100::/32 2a06:98c0::/29 2c0f:f248::/32
		client_ip_headers CF-Connecting-IP
	}
}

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
		header_up X-Forwarded-For {client_ip}
	}

	reverse_proxy 127.0.0.1:8000 {
		header_up X-Forwarded-For {client_ip}
	}
}
