# Prints this machine's public IPv4 address, looked up over HTTPS, for temporary firewall rules
get_runner_ip() {
  local ip
  ip=$(curl -fsS --max-time 10 https://ipinfo.io/ip) || return 1
  if [[ ! "$ip" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then
    echo "ERROR: unexpected response from the public IP lookup" >&2
    return 1
  fi
  echo "$ip"
}
