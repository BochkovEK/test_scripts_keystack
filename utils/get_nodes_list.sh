#!/bin/bash

# Hosts file format: <ip> <hostname> [aliases...] [# comment]
# The node list is printed as hostname:ip pairs on a single line.

default_hosts_path="/etc/hosts"
default_rmi_suffix="rmi"

NODES_TYPE="${NODES_TYPE:-all}"
NODES_NAME="${NODES_NAME:-}"
TS_DEBUG="${TS_DEBUG:-false}"
TS_HOSTS_PATH="${TS_HOSTS_PATH:-$default_hosts_path}"
RETURN_TYPE_NODE_NAME="${RETURN_TYPE_NODE_NAME:-}"
RMI_SUFFIX="${RMI_SUFFIX:-$default_rmi_suffix}"

while [[ -n "${1:-}" ]]; do
    case "$1" in
        --help)
            cat <<EOF
Usage: $0 [OPTIONS]

Options:
  -nt, -type_of_nodes <type>   Match a node type in a hostname or alias
                             ('all' selects lcm, comp, ctrl, net, strg, storage)
  -nn, -nodes_name <names>     Resolve specific node names (space-separated)
  -h, -hosts_path <path>       Hosts file (default: $default_hosts_path)
  -suffix <suffix>            RMI suffix (default: $default_rmi_suffix)
  -return_type <node_name>    Return the type of the specified node
  -debug                      Enable debug output
  --help                      Show this help
EOF
            exit 0
            ;;
        -debug)
            TS_DEBUG="true"
            shift
            ;;
        -nt|-type_of_nodes|-nn|-nodes_name|-h|-hosts_path|-suffix|-return_type)
            if [[ -z "${2:-}" ]]; then
                printf 'ERROR: Missing value for %s\n' "$1" >&2
                exit 1
            fi

            case "$1" in
                -nt|-type_of_nodes) NODES_TYPE="$2" ;;
                -nn|-nodes_name) NODES_NAME="$2" ;;
                -h|-hosts_path) TS_HOSTS_PATH="$2" ;;
                -suffix) RMI_SUFFIX="$2" ;;
                -return_type) RETURN_TYPE_NODE_NAME="$2" ;;
            esac

            shift 2
            ;;
        --)
            break
            ;;
        *)
            NODES_TYPE="$1"
            shift
            ;;
    esac
done

find_in_hosts_file() {
    local hostname="$1"

    awk -v hostname="$hostname" '
        NF < 2 || $1 ~ /^#/ { next }

        {
            for (field = 2; field <= NF && $field !~ /^#/; field++) {
                if ($field == hostname) {
                    print $1
                    exit
                }
            }
        }
    ' "$TS_HOSTS_PATH"
}

resolve_hostname_to_ips() {
    local host ip
    local resolved_nodes=()

    for host in "${NODES[@]}"; do
        ip=$(find_in_hosts_file "$host") || return 1

        if [[ -n "$ip" ]]; then
            resolved_nodes+=("$host:$ip")
        else
            printf 'Warning: failed to resolve %s\n' "$host" >&2
            resolved_nodes+=("unresolved:$host")
        fi
    done

    printf '%s\n' "${resolved_nodes[*]}"
}

parse_hosts() {
    local matches

    if [[ ${#NODES[@]} -eq 0 ]]; then
        matches=$(awk -v node_type="$NODES_TYPE" '
            BEGIN {
                if (node_type == "all") {
                    count = split("lcm comp ctrl net strg storage", types, " ")
                    for (i = 1; i <= count; i++) {
                        known_role[types[i]] = 1
                    }
                } else {
                    known_role[node_type] = 1
                }
            }

            NF < 2 || $1 ~ /^#/ { next }

            {
                for (field = 2; field <= NF && $field !~ /^#/; field++) {
                    name = $field
                    sub(/\..*$/, "", name)
                    count = split(name, parts, "-")

                    for (i = 1; i <= count; i++) {
                        if (parts[i] in known_role) {
                            print $2
                            next
                        }
                    }
                }
            }
        ' "$TS_HOSTS_PATH") || return 1

        if [[ -z "$matches" ]]; then
            printf 'ERROR: No nodes of type "%s" found in %s\n' \
                "$NODES_TYPE" "$TS_HOSTS_PATH" >&2
            return 1
        fi

        mapfile -t NODES <<< "$matches"
    fi

    if [[ "$TS_DEBUG" == "true" ]]; then
        printf 'Found nodes: %s\n' "${NODES[*]}" >&2
    fi

    resolve_hostname_to_ips
}

return_type() {
    local node_info

    node_info=$(grep -i -- "$RETURN_TYPE_NODE_NAME" "$TS_HOSTS_PATH" 2>/dev/null)

    if [[ "$TS_DEBUG" == "true" ]]; then
        printf 'Node info found: %s\n' "$node_info" >&2
    fi

    case "$node_info" in
        *ctrl*)       printf '%s\n' "ctrl" ;;
        *comp*|*cmpt*) printf '%s\n' "comp" ;;
        *strg*|*storage*) printf '%s\n' "strg" ;;
        *net*)        printf '%s\n' "net" ;;
        *rmi*)        printf '%s\n' "rmi" ;;
        *)            printf '\n' ;;
    esac
}

if [[ "$TS_DEBUG" == "true" ]]; then
    printf 'Hosts file: %s\nNode type: %s\n' "$TS_HOSTS_PATH" "$NODES_TYPE" >&2
fi

if [[ ! -f "$TS_HOSTS_PATH" || ! -r "$TS_HOSTS_PATH" ]]; then
    printf 'ERROR: Hosts file is missing or unreadable: %s\n' "$TS_HOSTS_PATH" >&2
    exit 1
fi

if [[ -n "$RETURN_TYPE_NODE_NAME" ]]; then
    return_type
    exit $?
fi

if [[ -n "$NODES_NAME" ]]; then
    IFS=' ' read -r -a NODES <<< "$NODES_NAME"
    resolve_hostname_to_ips
    exit $?
fi

parse_hosts