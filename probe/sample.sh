#!/bin/sh
# In the tc container of the server, every few ms: the clock, the bytes waiting in netem, and for each connection its port, cwnd, ssthresh, bytes sent, not sent and in flight.
while :; do
  echo "$(date +%s%N) $(tc -s qdisc show dev eth0 | awk '/backlog/{print $2,$3}') | $(ss -tinH state established sport = :445 | awk '
    /^[^ \t]/{port=$4; sub(/.*:/,"",port); q=$2; next}
    {c=s=b=n=u="-"; for(i=1;i<=NF;i++){split($i,k,":"); if(k[1]=="cwnd")c=k[2]; if(k[1]=="ssthresh")s=k[2]; if(k[1]=="bytes_sent")b=k[2]; if(k[1]=="notsent")n=k[2]; if(k[1]=="unacked")u=k[2]} printf "%s:%s:%s:%s:%s:%s ",port,c,s,b,n,u}')"
done
