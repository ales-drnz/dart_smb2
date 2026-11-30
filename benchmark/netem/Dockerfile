# A relay with a shaped link, for the benchmarks: every byte between the
# client and Samba leaves through this container's eth0, where netem adds
# the delay and the rate limit of the profile (benchmark/netem/relay.sh).
# The delay applies once each way, so the round trip is twice it.
FROM alpine:3.22
RUN apk add --no-cache socat iproute2-tc
ENTRYPOINT ["socat"]
CMD ["TCP-LISTEN:445,fork,reuseaddr,nodelay", "TCP:samba:445,nodelay"]
