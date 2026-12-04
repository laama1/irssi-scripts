#!/usr/bin/python
"""
ip_info.py
version: 1.1
date: 2026-09-23
author: laama
LLM: vs code agent GPT-5.3 codex (and up)
Usage:
  python ip_info.py <ip-address>

Script will print all errors and status messages to ip_info.log in the same directory as the script.
All other output will be printed to stdout as a single line, comma-separated.

This script takes an IPv4 or IPv6 address as a parameter, 
- optionally gets GeoIP info from a local MaxMind GeoLite2 database, 
- or optionally checks the IP against ipinfo.io API.
- Pings the address to get latency,
- performs a reverse DNS lookup.
- Does NMAP to the found port, if IP address was found in a proxy list.
- Checks the IP against DNSBL lists.
- Keeps proxy lists updated by downloading them from GitHub if they are older than 1 day.

Requests (ipinfo, ping, dns lookup, proxy lookup from files, whois) will be done in parallel to save time.

Requires:
- Python 3.x
- pip install dnspython geoip2 dns.resolver requests. Maybe others.
- Maxmind GeoLite2 databases (City, ASN, Country) in the same directory as this script, in a subdirectory called geolite2. https://www.maxmind.com/en/geolite2/signup


TODO:
- Add more DNSBL lists if needed.
- Use offline cache for DNSBL-queries to speed up repeated checks for the same IP.
"""

import sys
import subprocess
import re
import ipaddress
import concurrent.futures
import dns.resolver
import dns.reversename
import geoip2.database
import os
import time
import requests

# SETTINGS:
use_ipinfo_io = False  # Set to True to use ipinfo.io API instead of local GeoLite2 databases (requires internet access and it is slow)
use_dnsbl = True  # Set to True to check the IP against DNSBL lists (requires internet access and it is slow)

# Setup proxy lists
socks4_url = "https://raw.githubusercontent.com/TheSpeedX/SOCKS-List/master/socks4.txt"
socks5_url = "https://raw.githubusercontent.com/TheSpeedX/SOCKS-List/master/socks5.txt"
http_url = "https://raw.githubusercontent.com/TheSpeedX/SOCKS-List/master/http.txt"

# Setup directories and file paths
script_dir = os.path.dirname(os.path.abspath(__file__))
logs_dir = script_dir + '/logs'
geoip_dir = script_dir + '/geolite2'
proxy_file_list_dir = script_dir + '/proxy_lists'
log_file_path = logs_dir + '/ip_info.log'
geoip_city_db_location = script_dir + '/geolite2/GeoLite2-City.mmdb'
geoip_asn_db_location = script_dir + '/geolite2/GeoLite2-ASN.mmdb'
geoip_country_db_location = script_dir + '/geolite2/GeoLite2-Country.mmdb'

proxy_file_list = {
	proxy_file_list_dir + '/socks4.txt': socks4_url,
	proxy_file_list_dir + '/socks5.txt': socks5_url,
	proxy_file_list_dir + '/http.txt': http_url
}

# Setup dns blacklist hosts to check against. These are public DNSBL zones that can be queried for IP reputation.
dnsbl_hosts = [
	"dnsbl.dronebl.org",
	"rbl.efnetrbl.org",
	"dnsbl.swiftbl.net",
	"combined.abuse.ch",
	"bogons.cymru.com",
	"rbl.ircbl.org",
	# does not respond? "rbl.evilnet.org",
]

# Collect output fragments during checks and print them as one comma-separated line at the end.
output_buffer = []
nmap_cache = []

def ensure_logs_dir():
	"""
	Create script_dir/logs when missing.
	"""
	if not os.path.isdir(logs_dir):
		os.makedirs(logs_dir)

def ensure_geoip_dir():
	"""
	Create script_dir/geolite2 when missing.
	"""
	if not os.path.isdir(script_dir + '/geolite2'):
		os.makedirs(script_dir + '/geolite2')

def ensure_proxy_lists_dir():
	"""
	Create script_dir/proxy_lists when missing.
	"""
	if not os.path.isdir(proxy_file_list_dir):
		os.makedirs(proxy_file_list_dir)

def log_to_file(logtext):
	"""
	Logs messages to ip_info.log with timestamp.
	"""
	timestamp = time.strftime("%Y-%m-%d %H:%M:%S")
	logtext = f"[{timestamp}] {logtext}"
	with open(log_file_path, 'a') as log_file:
		log_file.write(logtext + '\n')

def check_age_of_proxy_lists():
	"""
	Returns the age of the last proxy list file and logs all the ages in days.
	"""
	for file, url in proxy_file_list.items():
		if os.path.exists(file):
			mod_time = os.path.getmtime(file)
			age_days = (time.time() - mod_time) / (24 * 3600)
			log_to_file(f"{file} age: {age_days:.2f} days")
		else:
			log_to_file(f"{file} does not exist.")
			age_days = 100
	return age_days

def download_proxy_lists():
	"""
	Downloads proxy lists from GitHub and saves them to local files.
	"""
	for file, url in proxy_file_list.items():
		try:
			response = requests.get(url)
			response.raise_for_status()
			with open(file, 'w') as f:
				f.write(response.text)
			log_to_file(f"Downloaded and saved {file}")
		except Exception as e:
			log_to_file(f"Failed to download {file} from {url}: {e}")

def check_if_ip_in_proxy_lists(ip):
	"""
	Checks if the given IP is listed in any of the local proxy lists.
	Performs NMAP on the found port if applicable.
	"""
	target_ip = normalize_ip_address(ip)
	if target_ip is None:
		return []

	proxy_matches = []
	for file, url in proxy_file_list.items():
		shortfilename = os.path.splitext(os.path.basename(file))[0]  # 'socks4', 'socks5', or 'http'
		try:
			with open(file, 'r') as f:
				for line in f:
					entry_ip, port = parse_proxy_list_entry(line)
					if entry_ip is None:
						continue
					if entry_ip == target_ip:
						proxy_matches.append(shortfilename + ": " + line.strip())
						if port:
							nmap_result = _nmap_given_port(target_ip, port)
							if nmap_result:
								proxy_matches.append(f"Nmap result: {nmap_result}")
		except Exception as e:
			log_to_file(f"Failed to read {file}: {e}")
	return proxy_matches

def normalize_ip_address(ip):
	"""
	Parse and normalize an IP address string using the ipaddress module. Returns an ipaddress object or None if invalid.
	"""
	try:
		return ipaddress.ip_address(ip)
	except ValueError as e:
		log_to_file(f"Invalid IP address {ip}: {e}")
		return None

def parse_proxy_list_entry(line):
	"""
	Parse one proxy list line and return (ip_object, port_or_none).
	Supports IPv4, IPv6, [IPv6]:port, and IPv4:port formats.
	"""
	def _try_parse_ip(text):
		"""Parse IP without logging; parser may try multiple formats per line."""
		try:
			return ipaddress.ip_address(text)
		except ValueError:
			return None

	entry = line.strip()
	if not entry or entry.startswith('#'):
		return None, None

	token = entry.split()[0]

	# Bracket notation: [2001:db8::1]:8080
	if token.startswith('[') and ']' in token:
		end_idx = token.find(']')
		host = token[1:end_idx]
		rest = token[end_idx + 1:]
		port = rest[1:] if rest.startswith(':') and rest[1:].isdigit() else None
		ip_obj = _try_parse_ip(host)
		return ip_obj, port

	# Direct IP (IPv4 or IPv6) without port.
	ip_obj = _try_parse_ip(token)
	if ip_obj is not None:
		return ip_obj, None

	# host:port, where host may be IPv4 or unbracketed IPv6.
	if ':' in token:
		host_candidate, port_candidate = token.rsplit(':', 1)
		if port_candidate.isdigit():
			host_ip = _try_parse_ip(host_candidate)
			if host_ip is not None:
				return host_ip, port_candidate

	return None, None

def _nmap_given_port(ip, port):
	"""
	Use simple nmap command to scan ip and port, return the result line if success.
	Use nmap_cache to avoid redundant scans, because the ip found in proxy lists may be scanned multiple times otherwise.
	IP address should be normalized allready.
	"""
	if (nmap_cache[(ip, port)]):
		log_to_file(f"Using cached nmap result for {ip}:{port}")
		return nmap_cache[(ip, port)]
	try:
		cmd = ['nmap']
		cmd.append('-Pn')
		try:
			if ipaddress.ip_address(ip).version == 6:
				cmd.append('-6')
		except ValueError:
			pass
		cmd.extend(['-p', str(port), ip])

		completed = subprocess.run(cmd, capture_output=True, text=True)
		if completed.returncode == 0:
			lines = completed.stdout.splitlines()
			target = "PORT   STATE SERVICE"
			next_line = None
			for i, line in enumerate(lines):
				if line.strip() == target:
					if i + 1 < len(lines):
						next_line = re.sub(r'\s+', ' ', lines[i + 1].strip())
					break
			if next_line and next_line.startswith(str(port)):
				nmap_cache[(ip, port)] = next_line
				return next_line

		nmap_cache[(ip, port)] = None
		return None
	except Exception as e:
		log_to_file(f"Failed to run nmap on {ip}:{port}: {e}")
		return None

def _ping_ip(ip):
	"""
	Pings the given IP address and returns the latency in milliseconds.
	-c count = 2
	-W wait time = 1 second
	-l preload = 2
	"""
	try:
		completed = subprocess.run([
			'ping', '-c', '2', '-W', '1', '-l', '2', ip
		], capture_output=True, text=True)
		if completed.returncode == 0:
			match = re.search(r'time=([0-9.]+)\s*ms', completed.stdout)
			if match:
				return float(match.group(1))
		return None
	except Exception:
		return None

def _ipinfo_io(ip):
	"""
	Fetches IP information from ipinfo.io API.
	"""
	try:
		response = requests.get(f"https://ipinfo.io/{ip}/json")
		response.raise_for_status()
		data = response.json()
		country = data.get('country')
		city = data.get('city')
		region = data.get('region')
		org = data.get('org')
		hostname = data.get('hostname')
		return country, city, region, org, hostname
	except Exception as e:
		log_to_file(f"Failed to get info from ipinfo.io for {ip}: {e}")
		return None, None, None, None, None

def whois_ip(ip):
	"""
	Run whois for an IP address and return the ASN operator/organization.
	"""
	if normalize_ip_address(ip) is None:
		return []

	try:
		completed = subprocess.run(
			['whois', ip],
			capture_output=True,
			text=True,
			timeout=4
		)
	except FileNotFoundError:
		log_to_file("Failed to run whois: whois command not found")
		return []
	except subprocess.TimeoutExpired:
		log_to_file(f"Failed to run whois for {ip}: command timed out")
		return []
	except Exception as e:
		log_to_file(f"Failed to run whois for {ip}: {e}")
		return []

	if completed.returncode != 0:
		error_text = completed.stderr.strip() or completed.stdout.strip()
		log_to_file(f"whois failed for {ip}: {error_text}")
		return []

	field_priority = (
		'cidr',
		'organization',
		#'orgname',
		#'organisation',
		#'netname',
		#'descr',
		#'owner',
	)
	found_fields = {}
	results = []
	for line in completed.stdout.splitlines():
		if ':' not in line or line.lstrip().startswith(('%', '#')):
			continue
		field, value = line.split(':', 1)
		field = field.strip().lower()
		value = value.strip()
		if value and field in field_priority and field not in found_fields:
			#found_fields[field] = re.sub(r'\s+', ' ', value)
			found_fields[field] = value

	for field in field_priority:
		if field in found_fields:
			fieldname = field.capitalize()
			results.append(f"{fieldname}: {found_fields[field]}")

	return results

def get_geoip_info(ip):
	"""
	Fetches GeoIP information from local MaxMind GeoLite2 databases.
	"""
	try:
		city_reader = geoip2.database.Reader(geoip_city_db_location)
		asn_reader = geoip2.database.Reader(geoip_asn_db_location)
		# not in use country_reader = geoip2.database.Reader(geoip_country_db_location)
		city_resp = city_reader.city(ip)
		asn_resp = asn_reader.asn(ip)
		country = city_resp.country.name
		city = city_resp.city.name
		asn = asn_resp.autonomous_system_organization
		city_reader.close()
		asn_reader.close()
		# not in use country_reader.close()
		return country, city, asn
	except Exception as e:
		log_to_file(f"Failed to get GeoIP info for {ip}: {e}")
		return None, None, None


def reverse_dns(ip):
	"""
	Performs a reverse DNS lookup for the given IP address. (PTR record)
	"""
	try:
		addr = dns.reversename.from_address(ip)
		resolver = dns.resolver.Resolver()
		answer = resolver.resolve(addr, "PTR", lifetime=3.0)
		if answer:
			return str(answer[0]).rstrip('.')
	except Exception:
		return None

def _normalize_ip_for_dnsbl(ip):
	"""
	Return an IP address object suitable for DNSBL checks.
	IPv4-mapped IPv6 is converted to IPv4.
	"""
	try:
		parsed_ip = ipaddress.ip_address(ip)
		if isinstance(parsed_ip, ipaddress.IPv6Address) and parsed_ip.ipv4_mapped:
			return parsed_ip.ipv4_mapped
		return parsed_ip
	except ValueError as e:
		log_to_file(f"Invalid IP address for DNSBL check {ip}: {e}")
	return None


def get_dnsbl_reverse_name(parsed_ip):
	"""
	Build the DNSBL reversed name prefix for IPv4 or IPv6 address.
	Example: 1.2.3.4 -> 4.3.2.1
	"""
	if isinstance(parsed_ip, ipaddress.IPv4Address):
		return '.'.join(reversed(str(parsed_ip).split('.')))

	# IPv6 nibble format (without the trailing ip6.arpa)
	hex_nibbles = parsed_ip.exploded.replace(':', '')
	return '.'.join(reversed(hex_nibbles))

def query_dnsbl_host(reversed_ip, dnsbl_host):
	"""
	Query a single DNSBL zone and return formatted match fragments.
	"""
	query_name = f"{reversed_ip}.{dnsbl_host}"
	resolver = dns.resolver.Resolver()
	resolver.lifetime = 3.0
	resolver.timeout = 3.0
	matches = []

	for record_type in ("A", "AAAA"):
		try:
			answers = resolver.resolve(query_name, record_type)
			for answer in answers:
				matches.append(f"{dnsbl_host} {record_type}: {answer}")
		except (dns.resolver.NXDOMAIN, dns.resolver.NoAnswer, dns.resolver.NoNameservers):
			continue
		except dns.exception.Timeout:
			log_to_file(f"DNSBL query timed out for {query_name} ({record_type})")
		except Exception as e:
			log_to_file(f"DNSBL query failed for {query_name} ({record_type}): {e}")

	return matches

def check_dnsbl_lists(ip):
	"""
	Check IP address against configured DNSBL zones and append matches to output.
	Running against each dnsbl_hosts can be slow, so consider limiting the list if speed is a concern.
	We are running each dnsbl_hosts in parallel.
	"""
	parsed_ip = _normalize_ip_for_dnsbl(ip)
	if not parsed_ip:
		return []

	reversed_ip = get_dnsbl_reverse_name(parsed_ip)
	matches = []
	with concurrent.futures.ThreadPoolExecutor(max_workers=len(dnsbl_hosts)) as executor:
		future_to_host = {
			executor.submit(query_dnsbl_host, reversed_ip, dnsbl_host): dnsbl_host
			for dnsbl_host in dnsbl_hosts
		}
		for future in concurrent.futures.as_completed(future_to_host):
			matches.extend(future.result())

	return matches

def format_dnsbl_output(ip):
	"""
	Fetch DNSBL matches for the given IP and return formatted output fragments.
	"""
	results = []
	results.extend(check_dnsbl_lists(ip))
	if results:
		results.insert(0, "DNSBL matches")
	return results

def format_ipinfo_output(ip):
	"""
	Fetch IP info and return formatted output fragments.
	"""
	results = []
	country, city, region, org, hostname = _ipinfo_io(ip)
	if country:
		results.append(f"Country: {country}")
	if city:
		results.append(f"City: {city}")
	if region:
		results.append(f"Region: {region}")
	if org:
		results.append(f"Org: {org}")
	if hostname:
		results.append(f"Hostname: {hostname}")
	return results

def format_local_geoip_output(ip):
	"""
	Fetch local GeoIP and PTR data and return formatted output fragments.
	"""
	results = []
	country, city, asn = get_geoip_info(ip)
	if country:
		results.append(f"Country: {country}")
	if city:
		results.append(f"City: {city}")
	if asn:
		results.append(f"ASN: {asn}")
	hostname = reverse_dns(ip)
	if hostname:
		results.append(f"Hostname: {hostname}")
	return results

def format_ping_output(ip):
	"""
	Run ping and return a formatted output fragment when available.
	"""
	latency = _ping_ip(ip)
	if latency:
		return [f"Ping: {latency} ms"]
	return []

def main():
	if len(sys.argv) != 2:
		print("Usage: python ip_info.py <ip-address>")
		sys.exit(1)
	ip = sys.argv[1]

	if check_age_of_proxy_lists() > 1:
		download_proxy_lists()

	info_func = format_ipinfo_output if use_ipinfo_io else format_local_geoip_output
	with concurrent.futures.ThreadPoolExecutor(max_workers=5) as executor:
		info_future = executor.submit(info_func, ip)
		ping_future = executor.submit(format_ping_output, ip)
		proxy_future = executor.submit(check_if_ip_in_proxy_lists, ip)
		dnsbl_future = executor.submit(format_dnsbl_output, ip) if use_dnsbl else None
		whois_future = executor.submit(whois_ip, ip)

		output_buffer.extend(info_future.result())
		output_buffer.extend(ping_future.result())
		output_buffer.extend(proxy_future.result())
		if dnsbl_future:
			output_buffer.extend(dnsbl_future.result())
		output_buffer.extend(whois_future.result())

	if output_buffer:
		print(', '.join(output_buffer))
	else:
		print("No information found for the given IP address.")

if __name__ == "__main__":
	ensure_logs_dir()
	ensure_geoip_dir()
	ensure_proxy_lists_dir()
	main()