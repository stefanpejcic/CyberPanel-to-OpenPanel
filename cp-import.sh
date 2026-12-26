#!/bin/bash
pid=$$
script_dir=$(dirname "$0")
timestamp="$(date +'%Y-%m-%d_%H-%M-%S')"
start_time=$(date +%s)
DEBUG=true



# ======================================================================
# START HELPER FUNCTIONS

usage() {
    echo "Usage: $0 --backup-location='<path>' --plan-name='<plan_name>' [--dry-run] [--reseller=<reseller>]"
    echo
    echo "Example: $0 --backup-location='/home/backup-7.29.2024_13-22-32_pejcic.tar.gz' --plan-name='Standard plan' --dry-run"
    exit 1
}

log() {
    local timestamp=$(date +'%Y-%m-%d %H:%M:%S')
    echo "[$timestamp] $1" | tee -a "$LOG_FILE"
}

debug_log() {
    if [ "$DEBUG" = true ]; then
        log "DEBUG: $1"
    fi
}

dry_run() {
    local msg="$1"
    if [ "$DRY_RUN" = true ]; then
        log "DRY RUN: $msg"
        return 0
    fi
    return 1
}

handle_error() {
    log "FATAL ERROR: An error occurred in function '$1' on line $2"
    cleanup
    exit 1
}

trap 'handle_error "${FUNCNAME[-1]}" "$LINENO"' ERR

cleanup() {
    log "Cleaning up temporary files and directories"
    rm -rf "$backup_dir"
}

# OpenAdmin sends the values in quotes
strip_quotes() {
    local str="$1"
    str="${str%[\"\']}"
    echo "${str#[\"\']}"
}

define_data_and_log(){
    local backup_location=""
    plan_name=""
    DRY_RUN=false

    for arg in "$@"; do
        case $arg in
            --backup-location=*) backup_location=$(strip_quotes "${arg#*=}") ;;
            --plan-name=*)       plan_name=$(strip_quotes "${arg#*=}") ;;
            --dry-run)           DRY_RUN=true ;;
            --post-hook=*)       post_hook=$(strip_quotes "${arg#*=}") ;;
			--reseller=*)        reseller=$(strip_quotes "${arg#*=}") ;;
            *)                   usage ;;
        esac
    done

	[[ -z "$backup_location" || -z "$plan_name" ]] && usage

    base_name="$(basename "$backup_location")"
    base_name_no_ext="${base_name%.*}"
    local log_dir="/var/log/openpanel/admin/imports"
    mkdir -p $log_dir
    LOG_FILE="$log_dir/${base_name_no_ext}_${timestamp}.log"
    echo "Import started, log file: $LOG_FILE"
    main
}

command_exists() {
    command -v "$1" >/dev/null 2>&1
}

install_dependencies() {
    log "Checking and installing dependencies..."
    install_needed=false
    commands=(jq rsync)

    [[ "$backup_filename" == *.zip ]] && commands+=(unzip)
    [[ "$backup_filename" == *.tar || "$backup_filename" == *.tar.gz || "$backup_filename" == *.tgz || "$backup_filename" == *.gz ]] && commands+=(tar pigz)

    for cmd in "${commands[@]}"; do
        command_exists "$cmd" || { install_needed=true; break; }
    done

    if [ "$install_needed" = true ]; then
        if command_exists apt-get; then
            log "Detected APT package manager. Updating..."
            apt-mark hold linux-image-generic linux-headers-generic >/dev/null 2>&1
            apt-get update -y >/dev/null 2>&1
            for cmd in "${commands[@]}"; do
                if ! command_exists "$cmd"; then
                    log "Installing $cmd (APT)"
                    apt-get install -y --no-upgrade --no-install-recommends "$cmd" >/dev/null 2>&1
                fi
            done
            apt-mark unhold linux-image-generic linux-headers-generic >/dev/null 2>&1
        elif command_exists dnf; then
            log "Detected DNF package manager. Updating..."
            dnf -y makecache >/dev/null 2>&1
            for cmd in "${commands[@]}"; do
                if ! command_exists "$cmd"; then
                    log "Installing $cmd (DNF)"
                    dnf install -y "$cmd" >/dev/null 2>&1
                fi
            done
        else
            log "Error: Unsupported package manager. Please install dependencies manually."
            exit 1
        fi
        log "Dependencies installed successfully."
    else
        log "All required dependencies are already installed."
    fi
}

validate_plan_exists(){
	opencli plan-list --json | grep -qw "$plan_name" || { log "FATAL ERROR: Plan name '$plan_name' does not exist."; exit 1; }
}

# the backup comes from a customer: a link outside public_html/ would make root read or write any file on this server
remove_unsafe_entries() {
    local removed
    if [ -L "$real_backup_files_path/public_html" ] || [ ! -d "$real_backup_files_path/public_html" ]; then
        log "FATAL ERROR: There is no public_html folder in the backup."
        exit 1
    fi
    removed=$(find "$backup_dir" -path "$real_backup_files_path/public_html" -prune -o ! -type f ! -type d -print -exec rm -f {} + | wc -l)
    find "$backup_dir" \( -type b -o -type c -o -type p -o -type s \) -delete
    find "$backup_dir" -type f -perm /6000 -exec chmod a-s {} +
    [ "$removed" -eq 0 ] || log "WARNING: Removed $removed link(s) and special file(s) from the backup."
}

valid_domain() {
    [[ "$1" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$ ]]
}

owns_domain() {
    [ "$(opencli domains-whoowns "$1" 2>/dev/null | awk -F': ' '{print $2}')" = "$cyberpanel_username" ]
}

# databases are imported inside the account's own container, a dump can carry client commands like "system" and they would run here as root
user_podman() {
    CONTAINER_HOST=unix:///hostfs/run/user/$(id -u "$cyberpanel_username")/podman/podman.sock podman "$@"
}
user_mysql() {
    user_podman exec -i "$mysql_type" sh -c 'exec "$(command -v mariadb || command -v mysql)" -uroot "$@"' sh "$@"
}

# END HELPER FUNCTIONS
# ======================================================================



# ======================================================================
# CHECK BACKUP FILE EXTENSION AND DETERMINE SIZE NEEDED FOR RESTORE
check_if_valid_cp_backup() {
    local backup_location="$1"
    backup_filename=$(basename "$backup_location")

    ARCHIVE_SIZE=$(stat -c%s "$backup_location")

    extraction_command="tar -xzf"
    multiplier=2

    case "$backup_filename" in
        cpmove-*.tar.gz) log "Identified cpmove backup" ;;
        backup-*.tar.gz|*.tar.gz) log "Identified gzipped tar backup" ;;
        *.tgz) log "Identified tgz backup"; multiplier=3 ;;
        *.tar) log "Identified tar backup"; extraction_command="tar -xf"; multiplier=3 ;;
        *.zip) log "Identified zip backup"; extraction_command="unzip"; multiplier=3 ;;
        *) log "FATAL ERROR: Unrecognized backup format: $backup_filename"; exit 1 ;;
    esac

    EXTRACTED_SIZE=$((ARCHIVE_SIZE * multiplier))
}

# ======================================================================
# DECOMPRESS GZIPPED ARCHIVES ONCE, REUSED FOR BOTH VALIDATION AND EXTRACTION
# (avoids paying the gzip decompression cost twice on large backups)
prepare_extraction_source() {
    local backup_location="$1"

    if [ "$extraction_command" = "tar -xzf" ]; then
        raw_tar_file="${backup_dir}/.raw_extract.tar"
        log "Decompressing archive once to reuse for validation and extraction"
        # the size in the archive can be wrong, and the same data is unpacked next to it once more
        local limit=$(( AVAILABLE_TMP / 2 ))
        pigz -dc -- "$backup_location" 2>>"$LOG_FILE" | head -c "$((limit + 1))" > "$raw_tar_file"
        local pigz_status=${PIPESTATUS[0]}
        if [ "$(stat -c %s "$raw_tar_file")" -gt "$limit" ]; then
            log "FATAL ERROR: Not enough disk space, the extracted backup is bigger than $((limit / 1048576)) MB."
            exit 1
        fi
        if [ "$pigz_status" -ne 0 ]; then
            log "FATAL ERROR: Failed to decompress backup archive."
            exit 1
        fi
        extraction_source="$raw_tar_file"
    else
        raw_tar_file=""
        extraction_source="$backup_location"
    fi
}

# ======================================================================
# VALIDATE ARCHIVE ENTRIES DO NOT ESCAPE THE EXTRACTION DIRECTORY (ZIP SLIP)
validate_archive_paths() {
    local entries
    local entry

    if [ "$extraction_command" = "unzip" ]; then
        if [ "$(unzip -Zt -- "$extraction_source" 2>/dev/null | awk '{print $3 + 0}')" -gt "$AVAILABLE_TMP" ]; then
            log "FATAL ERROR: Not enough disk space for the extracted backup."
            exit 1
        fi
        entries=$(unzip -Z1 -- "$extraction_source" 2>>"$LOG_FILE")
    else
        entries=$(tar -tf "$extraction_source" 2>>"$LOG_FILE")
    fi

    if [ -z "$entries" ]; then
        log "FATAL ERROR: Unable to list archive contents for validation."
        exit 1
    fi

    while IFS= read -r entry; do
        [ -z "$entry" ] && continue
        if [[ "$entry" == /* ]]; then
            log "FATAL ERROR: Unsafe absolute path in archive entry: $entry"
            log "Aborting import - this backup may be malicious (Zip Slip)."
            exit 1
        fi
        IFS='/' read -ra path_parts <<< "$entry"
        for part in "${path_parts[@]}"; do
            if [ "$part" = ".." ]; then
                log "FATAL ERROR: Unsafe path traversal detected in archive entry: $entry"
                log "Aborting import - this backup may be malicious (Zip Slip)."
                exit 1
            fi
        done
    done <<< "$entries"
}

# ======================================================================
# CHECK AVAILABLE DISK SPACE ON THE OPENPANEL SERVER
check_if_disk_available(){
    TMP_DIR="/tmp"
    HOME_DIR="/home"
    AVAILABLE_TMP=$(df -B1 --output=avail "$TMP_DIR" | tail -n 1)
    AVAILABLE_HOME=$(df -B1 --output=avail "$HOME_DIR" | tail -n 1)

    if [[ $AVAILABLE_TMP -ge $EXTRACTED_SIZE && $AVAILABLE_HOME -ge $EXTRACTED_SIZE ]]; then
        log "There is enough disk space to extract the archive and copy it to the home directory."
    else
        log "FATAL ERROR: Not enough disk space."
        if [[ $AVAILABLE_TMP -lt $EXTRACTED_SIZE ]]; then
            log "Insufficient space in the '/tmp' partition."
            log "Available: $AVAILABLE_TMP - Needed: $EXTRACTED_SIZE"
        fi
        if [[ $AVAILABLE_HOME -lt $EXTRACTED_SIZE ]]; then
            log "Insufficient space in the '/home' directory."
            log "Available: $AVAILABLE_HOME - Needed: $EXTRACTED_SIZE"
        fi
        exit 1
    fi
}

# ======================================================================
# EXTRACT BACKUP TO TMP LOCATION
extract_cyberpanel_backup() {
    backup_location="$1"
    backup_dir="$2"
    backup_dir="${backup_dir%.*}"
    log "Extracting backup from $backup_location to $backup_dir"
    mkdir -p "$backup_dir"

    if [ "$extraction_command" = "unzip" ]; then
        unzip -q "$extraction_source" -d "$backup_dir"
    else
        tar -xf "$extraction_source" -C "$backup_dir" 2>>"$LOG_FILE"
    fi

    if [ $? -eq 0 ]; then
        log "Backup extracted successfully."
        [ -n "$raw_tar_file" ] && rm -f "$raw_tar_file"
        # CyberPanel packs the files without a top folder, older backups have one
        real_backup_files_path=$(find "$backup_dir" -maxdepth 2 -name meta.xml -type f -printf '%h\n' | head -n 1)
        if [ -z "$real_backup_files_path" ]; then
            log "FATAL ERROR: meta.xml not found, this is not a CyberPanel backup."
            exit 1
        fi
        log "Extracted backup folder: $real_backup_files_path"
    else
        log "FATAL ERROR: Backup extraction failed."
        cleanup
        exit 1
    fi
}

get_mysql_type() {
    mysql_type=$(grep '^MYSQL_TYPE=' /home/$cyberpanel_username/.env | cut -d '=' -f2 | tr -d '"')
}

reload_user_quotas() {
	nohup bash -c 'opencli user-quota' >/dev/null 2>&1 &
	disown
}

collect_stats() {
    nohup bash -c "opencli docker-collect_stats '$cyberpanel_username'" >/dev/null 2>&1 &
	disown
}

# ======================================================================
# PARSE CYBERPANEL BACKUP METADATA FOR ACCOUNT AND SERVICE INFORMATION
parse_metadata() {
    log "Starting to parse CyberPanel metadata from meta.xml..."

    META_FILE="${real_backup_files_path}/meta.xml"

    get_xml_value() {
        local tag="$1"
        grep -oPm1 "(?<=<$tag>)[^<]+" "$META_FILE"
    }

    # the website's system user, as in cPanel. userName is the panel user who owns it, often admin and the same for many websites
    cyberpanel_username=$(get_xml_value "externalApp")
    cyberpanel_username="${cyberpanel_username:-$(get_xml_value "userName")}"
    main_domain=$(get_xml_value "masterDomain")
    cyberpanel_email=$(get_xml_value "email")
    php_version=$(get_xml_value "phpSelection")
    php_version="${php_version#PHP }"
    db_count=$(grep -o "<dbName>" "$META_FILE" | wc -l)
    email_count=$(grep -o "<emailAccount>" "$META_FILE" | wc -l)
    domains_count=$(grep -o "<path>" "$META_FILE" | wc -l)

    # these go into paths and commands
    if [[ ! "$cyberpanel_username" =~ ^[A-Za-z][A-Za-z0-9]*$ ]]; then
        log "FATAL ERROR: Username '$cyberpanel_username' has to start with a letter and contain only letters and numbers."
        exit 1
    fi
    if ! valid_domain "$main_domain"; then
        log "FATAL ERROR: '$main_domain' is not a valid domain name."
        exit 1
    fi
    [[ "$cyberpanel_email" =~ ^[A-Za-z0-9._%+][A-Za-z0-9._%+-]*@[A-Za-z0-9.-]+$ ]] || cyberpanel_email=""
    [[ "$php_version" =~ ^[0-9]+\.[0-9]+$ ]] || php_version=""

    cyberpanel_email="${cyberpanel_email:-admin@$main_domain}"
    php_version="${php_version:-inherit}"
	db_count="${db_count:-0}"
	email_count="${email_count:-0}"
	domains_count="${domains_count:-0}"

    log "Username:             $cyberpanel_username"
    log "Main Domain:          $main_domain"
    log "Email:                $cyberpanel_email"
    log "PHP Version:          $php_version"

    log "Additional metadata parsed:"
	log "Addon Domains Count:  $domains_count"
	log "Database Count:       $db_count"
    log "Email Account Count:  $email_count"

    log "Finished parsing CyberPanel metadata."
}

# ======================================================================
# CHECK USERNAME AVIABILITY BEFORE SGTARTING THE EXPORT PROCESS
check_if_user_exists(){
    log "Username: $cyberpanel_username"

    local existing_user=""
	existing_user=$(opencli user-list --json | jq -r '.data[] | select(.username == "'"$cyberpanel_username"'") | .id')

	if [ -n "$existing_user" ]; then
        log "FATAL ERROR: $cyberpanel_username already exists."
		cleanup
        exit 1
	fi

    log "Username $cyberpanel_username is available"
	log "Starting import process.."
}

# ======================================================================
# CREATE OPENPANEL USER
create_new_user() {
    local username="$1"
    local email="$3"
    local plan_name="$4"
	local reseller_arg=""

	dry_run "Would create user $username${reseller:+ for reseller $reseller} with email $email and plan $plan_name" && return

	if [ -n "$reseller" ]; then
	    log "Creating openpanel user for reseller $reseller and configuring services.."
	    reseller_arg="--reseller=$reseller"
	else
	    log "Creating openpanel user and configuring services.."
	fi

	create_user_command=$(opencli user-add "$cyberpanel_username" generate "$email" "$plan_name" $reseller_arg --no-sentinel 2>&1)
    while IFS= read -r line; do
        log "$line"
    done <<< "$create_user_command"

    if echo "$create_user_command" | grep -q "Successfully added user"; then
        log "WARNING: CyberPanel passwords can't be imported, the account has a random password. Set a new one: opencli user-password $username <new_password>"
    else
        log "FATAL ERROR: User addition failed. Response did not contain the expected success message."
        exit 1
    fi
}

# ======================================================================
# PHP VERSION
restore_php_version() {
    local php_version="$1"

    dry_run "Would set default PHP version $php_version for user $cyberpanel_username" && return

    # 'inherit' = OpenPanel default
    if [ "$php_version" == "inherit" ]; then
        log "PHP version is set to inherit. No changes will be made."
    else
        # custom version
        log "Setting PHP $php_version as the default version for all new domains."
        output=$(opencli php-default "$cyberpanel_username" --update "$php_version" 2>&1)
        while IFS= read -r line; do
            log "$line"
        done <<< "$output"
    fi
}

# ======================================================================
# MYSQL
restore_mysql() {
    local sandbox_warning_logged=false

    log "Restoring MySQL databases for user $cyberpanel_username"

    dry_run "Would restore MySQL databases for user $cyberpanel_username" && return

    # Workaround for MariaDB sandbox mode bug
    apply_sandbox_workaround() {
        local db_file="$1"
        local text_to_check='enable the sandbox mode'
        local first_line

        first_line=$(head -n 1 "${real_backup_files_path}/$db_file")
        if echo "$first_line" | grep -q "$text_to_check"; then
            if [ "$sandbox_warning_logged" = false ]; then
                log "WARNING: Database dumps were created on a MariaDB server with '--sandbox' mode. Applying workaround for backwards compatibility to MySQL (BUG: https://jira.mariadb.org/browse/MDEV-34183)"
                sandbox_warning_logged=true
            fi
            tail -n +2 "${real_backup_files_path}/$db_file" > "${real_backup_files_path}/${db_file}.workaround" && \
            mv "${real_backup_files_path}/${db_file}.workaround" "${real_backup_files_path}/$db_file"
        fi
    }


	declare -A db_users_passwords  # key: "dbName:dbUser" -> password
	declare -A db_users_hosts      # key: "dbName:dbUser" -> host
	databases_array=()             # list of database names
	
	current_db=""
	current_user=""
	current_host=""
	current_pass=""
	
	while IFS= read -r line; do
	    case "$line" in
	        *"<dbName>"*)
	            current_db=$(echo "$line" | sed -E 's/.*<dbName>([^<]+)<\/dbName>.*/\1/')
	            databases_array+=("$current_db")
	            ;;
	        *"<dbUser>"*)
	            current_user=$(echo "$line" | sed -E 's/.*<dbUser>([^<]+)<\/dbUser>.*/\1/')
	            ;;
	        *"<dbHost>"*)
	            current_host=$(echo "$line" | sed -E 's/.*<dbHost>([^<]+)<\/dbHost>.*/\1/')
	            ;;
	        *"<password>"*)
	            current_pass=$(echo "$line" | sed -E 's/.*<password>([^<]+)<\/password>.*/\1/')
	            # Save info in associative arrays
	            key="${current_db}:${current_user}"
	            db_users_passwords["$key"]="$current_pass"
	            db_users_hosts["$key"]="$current_host"
	            # Reset user-specific values for next <databaseUsers> block
	            current_user=""
	            current_host=""
	            current_pass=""
	            ;;
	    esac
	done < "$META_FILE"
	

	# CyberPanel can be set to compress the dumps
	for sql_file in "$real_backup_files_path"/*.sql.gz; do
		[ -f "$sql_file" ] && pigz -dc -- "$sql_file" | head -c "$((AVAILABLE_TMP / 2))" > "${sql_file%.gz}"
	done

	if compgen -G "$real_backup_files_path/*.sql" > /dev/null; then

		# STEP 1: Start MySQL container
        if [ "$mysql_type" = "mysql" ]; then
            mysql_version="8.0"
            sed -i 's/^MYSQL_VERSION=.*/MYSQL_VERSION="8.0"/' /home/"$cyberpanel_username"/.env
        fi
        log "Initializing $mysql_type service for user"
        cd "/home/$cyberpanel_username/" && CONTAINER_HOST=unix:///hostfs/run/user/$(id -u $cyberpanel_username)/podman/podman.sock podman-compose up -d "$mysql_type" >/dev/null 2>&1

        # STEP 3: Wait for MySQL to be ready (max 300 seconds)
		local max_wait=300
        log "Waiting for MySQL service to start... (max ${max_wait}s)"
        waited=0
        # on first start the image runs a temporary server with skip_networking, so wait for the real one
        while [ "$(user_mysql -N -B --execute="SELECT @@skip_networking;" 2>/dev/null </dev/null)" != "0" ]; do
            sleep 2
            waited=$((waited + 2))
            if [ "$waited" -ge "$max_wait" ]; then
                log "FATAL ERROR: $mysql_type did not become ready after $max_wait seconds"
                exit 1
            fi
        done
        log "$mysql_type is ready after $waited seconds"

        # STEP 4: Create and import databases
        total_databases=$(ls "$real_backup_files_path"/*.sql 2>/dev/null | wc -l)
        if [ "$total_databases" -gt 0 ]; then
			log "Starting import for $total_databases MySQL databases"
            current_db=1

			for db_name in "${databases_array[@]}"; do
                log "Creating database: $db_name (${current_db}/${total_databases})"
				if [[ ! "$db_name" =~ ^[A-Za-z0-9_][A-Za-z0-9_-]*$ ]]; then
					log "WARNING: Skipping database '$db_name', its name can't be used here"
					continue
				fi
				user_mysql </dev/null --execute="CREATE DATABASE IF NOT EXISTS \`$db_name\`;"

			    sql_file="${real_backup_files_path}/${db_name}.sql"
			    if [[ -f "$sql_file" ]]; then
			        log "Importing tables for database: $db_name"
					[ "$mysql_type" = "mysql" ] && apply_sandbox_workaround "$db_name.sql"
					user_mysql --database="$db_name" < "${real_backup_files_path}/$db_name.sql" && echo "Database: $db_name - Import tables OK" || echo "Database: $db_name - Import tables FAILED"
	    		fi

			    for key in "${!db_users_passwords[@]}"; do
			        if [[ $key == "$db_name:"* ]]; then
			            user="${key#*:}"

					    if [[ -z "$user" ]]; then
					        continue
					    fi

			            if [[ "$user" == "$cyberpanel_username" ]]; then
			                continue
			            fi
						
			            host="${db_users_hosts[$key]}"
			            password="${db_users_passwords[$key]}"
			            log "Creating user '$user'@'%' with access to $db_name"
						if [[ ! "$user" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*$ || ! "$password" =~ ^\*[0-9A-Fa-f]{40}$ ]]; then
							log "WARNING: Skipping database user '$user', the name or password can't be used here"
							continue
						fi
						user_mysql </dev/null --execute="CREATE USER IF NOT EXISTS '$user'@'%' IDENTIFIED WITH 'mysql_native_password' AS '$password'; GRANT ALL PRIVILEGES ON \`$db_name\`.* TO '$user'@'%'; FLUSH PRIVILEGES;" \
						&& echo "User: $user - create OK" || echo "User: $user - create FAILED"
			        fi
			    done
				current_db=$((current_db + 1))
			done
            log "Finished processing $((current_db - 1)) databases"
        else
            log "WARNING: No MySQL databases found"
        fi

    else
        log "No MySQL databases found to restore"
    fi
}

# ======================================================================
# SSL CERTIFICATES
restore_ssl() {
    local username="$1"

    dry_run "Would restore SSL certificates for user $username" && return

    log "Restoring SSL certificates"
    local data_dir="/home/$username/docker-data/volumes/${username}_html_data/_data"
    local pem domain cert_file key_file issuer subject name output installed=0
    for pem in "$real_backup_files_path"/*.cert.pem; do
        [ -f "$pem" ] || continue
        domain=$(basename "$pem" .cert.pem)
        if ! owns_domain "$domain"; then
            log "Skipping SSL for $domain: the domain wasn't added to this account"
            continue
        fi
        # the one with the CA chain
        [ -s "${pem%.cert.pem}.fullchain.pem" ] && pem="${pem%.cert.pem}.fullchain.pem"

        cert_file=$(mktemp)
        key_file=$(mktemp)
        awk '/-----BEGIN CERTIFICATE-----/,/-----END CERTIFICATE-----/' "$pem" > "$cert_file"
        awk '/-----BEGIN [A-Z ]*PRIVATE KEY-----/,/-----END [A-Z ]*PRIVATE KEY-----/' "$real_backup_files_path/$domain.privkey.pem" > "$key_file" 2>/dev/null
        issuer=$(openssl x509 -in "$cert_file" -noout -issuer 2>/dev/null)
        subject=$(openssl x509 -in "$cert_file" -noout -subject 2>/dev/null)

        # Caddy issues its own certificates, so only bring over ones it can't replace: valid, not self-signed, not from an automatic CA
        if [ ! -s "$key_file" ] || [ -z "$issuer" ]; then
            log "Skipping SSL for $domain: no certificate and key found for it"
        elif ! openssl x509 -in "$cert_file" -noout -checkend 0 >/dev/null 2>&1; then
            log "Skipping SSL for $domain: the certificate has expired, a new one will be issued automatically"
        elif [ "${issuer#issuer=}" = "${subject#subject=}" ]; then
            log "Skipping SSL for $domain: self-signed certificate, a new one will be issued automatically"
        elif echo "$issuer" | grep -qiE "Let'?s Encrypt|ZeroSSL"; then
            log "Skipping SSL for $domain: free certificate (${issuer#issuer=}), a new one will be issued automatically"
        else
            # domains-ssl only reads the files from the account's /var/www/html/
            name=".cyberpanel-import-ssl-$domain"
            install -m 600 -o "$username" -g "$username" "$cert_file" "$data_dir/$name.crt"
            install -m 600 -o "$username" -g "$username" "$key_file" "$data_dir/$name.key"
            log "Installing custom SSL certificate for $domain (${issuer#issuer=})"
            output=$(opencli domains-ssl "$domain" custom "/var/www/html/$name.crt" "/var/www/html/$name.key" 2>&1)
            while IFS= read -r line; do
                log "$line"
            done <<< "$output"
            rm -f "$data_dir/$name.crt" "$data_dir/$name.key"
            installed=$((installed + 1))
        fi
        rm -f "$cert_file" "$key_file"
    done

    log "Installed $installed custom SSL certificate(s)"
}


create_home_mountpoint() {
    dry_run "Would create a symlink from html_data volume to /home/$cyberpanel_username/" && return
    
sed -i '/^[[:space:]]*volumes:[[:space:]]*$/{
  N
  /- html_data:\/var\/www\/html\// s|$|\n      - html_data:/home/${CONTEXT}/|
}' /home/$cyberpanel_username/docker-compose.yml

}

# ======================================================================
# HOME DIR
restore_files() {
    dry_run "Would restore files from /home/$cyberpanel_username/public_html/ to html_data volume" && return

    du_needed_for_home=$(du -sh "$real_backup_files_path/public_html" | cut -f1)
    log "Restoring files ($du_needed_for_home) to html_data volume"
    local data_dir="/home/$cyberpanel_username/docker-data/volumes/${cyberpanel_username}_html_data/_data"
    local target="$data_dir"
    # newer backups have the whole home folder in public_html/, older ones only the website
    grep -q "<BackupWholeDir>1<" "$META_FILE" || target="$data_dir/public_html"
    mkdir -p "$target"
    (shopt -s dotglob nullglob; mv -- "$real_backup_files_path"/public_html/* "$target"/) || rsync -a "$real_backup_files_path/public_html/" "$target/" || log "WARNING: Some files could not be restored"
    # same permissions and owner user-add gives the volume
    chmod -R g+w "$data_dir"
    chown -R "$cyberpanel_username:$cyberpanel_username" "$data_dir"
}

# ======================================================================
# WORDPRESS SITES
restore_wordpress() {
    dry_run "Would restore WordPress sites for user $cyberpanel_username" && return

    log "Checking user files for WordPress installations to add to Site Manager interface.."
    output=$(opencli websites-scan $cyberpanel_username)
        while IFS= read -r line; do
            log "$line"
        done <<< "$output"    
}

# ======================================================================
# DOMAINS
restore_domains() {
		domains_count=$((domains_count + 1))
        log "Detected a total of $domains_count domains for user."

        current_domain_count=0
		
		declare -A addon_php_selection  # PHP version per domain
		declare -A addon_paths          # path per domain
		addon_domains_array=()           # list of addon domains
		
		# Read the metadata file line by line
		domain=""
		php_sel=""
		path=""
	
		while IFS= read -r line; do
		    case "$line" in
		        *"<domain>"*)
		            domain=$(echo "$line" | sed -E 's/.*<domain>([^<]+)<\/domain>.*/\1/')
		            ;;
		        *"<phpSelection>"*)
		            php_sel=$(echo "$line" | sed -E 's/.*<phpSelection>([^<]+)<\/phpSelection>.*/\1/')
		            ;;
		        *"<path>"*)
		            path=$(echo "$line" | sed -E 's/.*<path>([^<]+)<\/path>.*/\1/')
		            # Store values in arrays
		            addon_domains_array+=("$domain")
		            addon_php_selection["$domain"]="$php_sel"
		            addon_paths["$domain"]="$path"
		            # Reset variables for next block
		            domain=""
		            php_sel=""
		            path=""
		            ;;
		    esac
		done < "$META_FILE"


        create_domain(){
            domain="$1"
            original_docroot="$2"
			original_php="$3"
			php="${original_php#PHP }"

            current_domain_count=$((current_domain_count + 1))
            if [[ $domain == \*.* ]]; then
                log "WARNING: Skipping wildcard domain $domain"
            elif ! valid_domain "$domain"; then
                log "WARNING: Skipping domain '$domain', the name is not valid"
            else
				[[ "$php" =~ ^[0-9]+\.[0-9]+$ ]] || php=""
				if [[ "$original_docroot" =~ ^/home/"$main_domain"/[A-Za-z0-9._/-]*$ && "$original_docroot/" != *"/../"* ]]; then
					docroot="${original_docroot#/home/$main_domain/}"
					docroot="/var/www/html/$docroot"
				else
					docroot="/var/www/html/$domain"
				fi

                dry_run "Would restore $domain with --docroot ${docroot:-N/A}" && return

                if opencli domains-whoowns "$domain" | grep -q "not found in the database."; then
                    if [ -n "$php" ]; then
                        output=$(opencli domains-add "$domain" "$cyberpanel_username" --docroot "$docroot" --php_version "$php" 2>&1)
                        while IFS= read -r line; do
                            log "$line"
                        done <<< "$output"
                    else
                        output=$(opencli domains-add "$domain" "$cyberpanel_username" --docroot "$docroot" 2>&1)
                        while IFS= read -r line; do
                            log "$line"
                        done <<< "$output"                        
                    fi
                else
                    log "WARNING: $domain already exists and will not be added to this user."
                fi
            fi
        }

        log "Processing main (primary) domain.."
        create_domain "$main_domain" "/home/$main_domain/public_html/"

        if [ "${#addon_domains_array[@]}" -eq 0 ]; then
            log "No addon domains detected."
        else
        	log "Processing ${#addon_domains_array[@]} child/addon domain(s):"
	        for d in "${addon_domains_array[@]}"; do
                create_domain "$d" "${addon_paths[$d]}" "${addon_php_selection[$d]}"
            done
        fi

        log "Finished importing $domains_count domains"
}


# ======================================================================
# POST-IMPORT HOOK
run_custom_post_hook() {
    if [ -n "$post_hook" ]; then
        if [ -x "$post_hook" ]; then
            log "Executing post-hook script.."
            "$post_hook" "$cyberpanel_username"
        else
            log "WARNING: Post-hook file '$post_hook' is not executable or not found."
            exit 1
        fi
    fi
}

create_tmp_dir_and_path() {
    backup_dir=$(mktemp -d /tmp/cyberpanel_import_XXXXXX)
    # also when the import stops half-way
    trap 'rm -rf "$backup_dir"' EXIT
    log "Created temporary directory: $backup_dir"
}

success_message() {
    end_time=$(date +%s)
    elapsed=$(( end_time - start_time ))
    hours=$(( elapsed / 3600 ))
    minutes=$(( (elapsed % 3600) / 60 ))
    seconds=$(( elapsed % 60 ))

    log "Elapsed time: ${hours}h ${minutes}m ${seconds}s"

    dry_run "import process for user $cyberpanel_username completed" && return

    log "SUCCESS: Import for user $cyberpanel_username completed successfully."

    nohup opencli sentinel --action=user_create --title="User account '$cyberpanel_username' imported from CyberPanel backup" --message="User account '$cyberpanel_username' has been successfully imported from backup file '$backup_filename'" >/dev/null 2>&1 &
	disown
}

log_paths_are() {
    log "Log file: $LOG_FILE"
    log "PID: $pid"
}

start_message() {
    echo -e "
---------------- STARTING CYBERPANEL ACCOUNT IMPORT ----------------
--------------------------------------------------------------------

Currently supported features:

├─ DOMAINS:
│  ├─ Primary domain, Addons, Aliases and Subdomains
│  └─ SSL certificates
├─ WEBSITES:
│  └─ WordPress instalations
├─ DATABASES:
│    └─ MySQL databases and users
├─ PHP:
│    └─ PHP versions per domain
└─ FILES

***emails, crons, dns, ftp, nodejs/python, postgres are not yet supported***

--------------------------------------------------------------------
  if you experience any errors with this script, please report to
    https://github.com/stefanpejcic/CyberPanel-to-OpenPanel/issues
--------------------------------------------------------------------
"
}


# ======================================================================
# FTP
ftp_accounts_import() {

    if [ -f "$ftp_conf" ]; then
        log "WARNING: Importing PureFTPD accounts is not yet supported"
    fi
}

# ======================================================================
# EMAILS
import_email_accounts_and_data() {
        log "WARNING: Importing Email accounts is not yet supported"

        # TODO:
        # - check setting from openamdin where mails are stored
        # for each email check domain owner is the new user
        # mv email data to domain based dir
        # mv messages to domain based dir
        # list emails for user to confirm import
}


# ======================================================================

write_import_activity() {
    echo "$(date '+%Y-%m-%d %H:%M:%S')  $new_ip  Administrator ROOT user imported CyberPanel backup file" > /etc/openpanel/openpanel/core/users/$cyberpanel_username/activity.log
}



# MAIN
main() {
    start_message                                                              # what will be imported
    log_paths_are                                                              # where will we store the progress
    
    # STEP 1. PRE-RUN CHECKS
    check_if_valid_cp_backup "$backup_location"                                # is it?
    check_if_disk_available                                                    # calculate du needed for extraction
    validate_plan_exists                                                       # check if provided plan exists
    install_dependencies                                                       # install commands we will use for this script
    
    # STEP 2. EXTRACT
    create_tmp_dir_and_path                                                    # create /tmp/.. dir and set the path
    prepare_extraction_source "$backup_location"                               # decompress once
    validate_archive_paths                                                     # no paths out of the folder
    extract_cyberpanel_backup "$backup_location" "${backup_dir}"               # extract the archive
    remove_unsafe_entries                                                      # no links out of the backup
    parse_metadata                                                             # get data and configurations
    check_if_user_exists                                                       # only after extract we have username!

    # STEP 3. IMPORT
    create_new_user "$cyberpanel_username" "random" "$cyberpanel_email" "$plan_name"   # create user data and container
    setquota -u $cyberpanel_username 0 0 0 0 /                                     # set unlimited quota while we do import!
    #create_home_mountpoint                                                     # mount /var/www/html/ to /home/USERNAME 
    get_mysql_type                                                             # mysql or mariadb
    restore_files                                                              # homedir
    restore_php_version "$php_version"                                         # php v needs to run before domains
    restore_domains                                                            # add domains
    #restore_dns_zones
    restore_mysql                                                              # mysql databases, users and grants
    restore_ssl "$cyberpanel_username"                                         # ssl certs
    restore_wordpress                                                          # import wp sites to sitemanager
    opencli user-quota --update $cyberpanel_username                           # restore quota

    # STEP 4. IMPORT ENTERPRISE FEATURES
    import_email_accounts_and_data                                             # import emails, filters, forwarders..
    ftp_accounts_import                                                        # import ftp accounts
    
    reload_user_quotas                                                         # refresh du and inodes
    collect_stats                                                              # get cpu and ram usage
    write_import_activity

    # STEP 5. DELETE TMP FILES
    cleanup                                                                    # delete extracter files after import

    # STEP 6. NOTIFY USER
    success_message                                                            # have a 🍺

    # STEP 7. RUN ANY CUSTOM SCRIPTS
    run_custom_post_hook                                                       # any script to run after the import? example: edit dns on cp server, run tests, notify user, etc.
}

# ======================================================================
# ENTRYPOINT
define_data_and_log "$@"
