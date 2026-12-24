# shellcheck shell=bash
# ---------------------------------------------------------------------------
# See the NOTICE file distributed with this work for additional
# information regarding copyright ownership.
#
# This is free software; you can redistribute it and/or modify it
# under the terms of the GNU Lesser General Public License as
# published by the Free Software Foundation; either version 2.1 of
# the License, or (at your option) any later version.
#
# This software is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the GNU
# Lesser General Public License for more details.
#
# You should have received a copy of the GNU Lesser General Public
# License along with this software; if not, write to the Free
# Software Foundation, Inc., 51 Franklin St, Fifth Floor, Boston, MA
# 02110-1301 USA, or see the FSF site: http://www.fsf.org.
# ---------------------------------------------------------------------------
# Profile container: XWiki in a container, as the official image runs it. There is no systemd:
# no unit, and whatever runs the container restarts it. Sourced, never executed.
#
# xinit runs in one of three places:
#   - in the container of XWiki: its files are here, and its JVM is a process of this container;
#   - in a sidecar that shares the PID namespace of XWiki: the JVM is one of the processes it
#     sees, and the files of XWiki are behind /proc/<pid>/root, for the user of the JVM;
#   - in a sidecar that shares nothing: only what the configuration says is known, and only what
#     the network shows can be checked.

# The webapp directory and the JVM that were found, for xinit_profile_container_fill and
# xinit_jvm_pid.
_XINIT_CONTAINER_WEBAPP=""
_XINIT_CONTAINER_PID=""
# false when nothing tells that this JVM is the one of this container.
_XINIT_CONTAINER_PID_SURE=true

# _xinit_container_webapp <prefix>: print the directory of the XWiki webapp behind a prefix: the
# configured one, else the one of the official image, whatever its context. Returns 1 when
# there is none.
_xinit_container_webapp() {
  local root="${XINIT_ROOT:-}$1" webapp="${XINIT_LAYOUT[WEBAPP_DIR]-}" dir
  if [ -n "$webapp" ]; then
    [ -e "$root$webapp/WEB-INF/xwiki.properties" ] || return 1
    printf '%s\n' "$webapp"
    return 0
  fi
  for dir in "$root"/usr/local/tomcat/webapps/*/; do
    [ -e "${dir}WEB-INF/xwiki.properties" ] || continue
    dir="${dir%/}"
    printf '%s\n' "${dir#"$root"}"
    return 0
  done
  return 1
}

# _xinit_container_java_pids: print the PIDs of the java processes in sight, the lowest first.
_xinit_container_java_pids() {
  local root="${XINIT_ROOT:-}" file comm pid
  for file in "$root"/proc/[0-9]*/comm; do
    [ -r "$file" ] || continue
    comm=""
    read -r comm <"$file" || true
    [ "$comm" = java ] || continue
    pid="${file%/comm}"
    printf '%s\n' "${pid##*/}"
  done | sort -n
}

# _xinit_container_find: look for XWiki, here and then behind each JVM in sight. Sets
# XINIT_INSTALL_PREFIX and the two variables above. Returns 1 when XWiki is not in sight.
_xinit_container_find() {
  local pid webapp unsure=""
  _XINIT_CONTAINER_WEBAPP=""
  _XINIT_CONTAINER_PID=""
  _XINIT_CONTAINER_PID_SURE=true
  XINIT_INSTALL_PREFIX=""
  if webapp="$(_xinit_container_webapp "")"; then
    _XINIT_CONTAINER_WEBAPP="$webapp"
    # Its JVM is the first process of the container, or one that an init process started. Not
    # the JVM of another container that shares its processes with this one: that one has
    # another root.
    while read -r pid; do
      if [ -e "${XINIT_ROOT:-}/proc/$pid/root/" ]; then
        [ "${XINIT_ROOT:-}/proc/$pid/root/" -ef "${XINIT_ROOT:-}/" ] || continue
        _XINIT_CONTAINER_PID="$pid"
        _XINIT_CONTAINER_PID_SURE=true
        return 0
      fi
      # A JVM whose root cannot be seen, as the one of another user: taken when no JVM is
      # known to be of this container, and never sent a signal.
      [ -n "$unsure" ] || unsure="$pid"
    done < <(_xinit_container_java_pids)
    if [ -n "$unsure" ]; then
      _XINIT_CONTAINER_PID="$unsure"
      _XINIT_CONTAINER_PID_SURE=false
    fi
    return 0
  fi
  while read -r pid; do
    if webapp="$(_xinit_container_webapp "/proc/$pid/root")"; then
      XINIT_INSTALL_PREFIX="/proc/$pid/root"
      _XINIT_CONTAINER_WEBAPP="$webapp"
      _XINIT_CONTAINER_PID="$pid"
      return 0
    fi
  done < <(_xinit_container_java_pids)
  return 1
}

# Chosen when XWiki is in sight and nothing says that systemd runs it: no systemd here, and no
# unit that the admin named.
xinit_profile_container_detect() {
  [ ! -d "${XINIT_ROOT:-}/run/systemd/system" ] || return 1
  [ -z "${XINIT_LAYOUT[UNIT]-}" ] || return 1
  _xinit_container_find
}

xinit_profile_container_fill() {
  local root="${XINIT_ROOT:-}" webapp name endpoint
  # PROFILE=container may have been configured: detection did not run then.
  _xinit_container_find || true
  webapp="$_XINIT_CONTAINER_WEBAPP"
  [ -n "$webapp" ] || return 0
  xinit_layout_set WEBAPP_DIR "$webapp" detected
  # The URL is known in the container of XWiki only: elsewhere, localhost is another container.
  # Tomcat names the context after the directory, as it does after a context file.
  [ -z "$XINIT_INSTALL_PREFIX" ] || return 0
  [ "${webapp%/*}" = /usr/local/tomcat/webapps ] || return 0
  name="${webapp##*/}"
  if endpoint="$(xinit_tomcat_http_endpoint "$root/usr/local/tomcat/conf/server.xml")"; then
    xinit_layout_set BASE_URL "http://$endpoint$(xinit_tomcat_context_path "$name.xml")" detected
  fi
  return 0
}

# xinit_profile_container_files: print the files this profile reads, one per line.
xinit_profile_container_files() {
  [ -z "$XINIT_INSTALL_PREFIX" ] || return 0
  printf '%s\n' "${XINIT_ROOT:-}/usr/local/tomcat/conf/server.xml"
}
