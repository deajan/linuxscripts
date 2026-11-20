#!/usr/bin/env bash

# Quick and dirty KVM VM local storage move script
# Written by Orsiris de Jong

SCRIPT_BUILD=2026112001



LOG_FILE="/var/log/$(basename "$0").log"


SCRIPT_GOOD=true

# Make sure virsh output is consistent
export LANG=C

log() {
    __log_line="${1}"
    __log_level="${2:-INFO}"

    __log_line="${__log_level}: ${__log_line}"
    echo "${__log_line}" >> "${LOG_FILE}"
    echo "${__log_line}"

    if [ "${__log_level}" = "ERROR" ]; then
        SCRIPT_GOOD=false
    fi
}


move_storage() {
        # Filter disk images only
        xml_dumped=false
        xml_ok=false
        disk_pivoted=false
        vm_xml="${DST_DIR}/${VM_NAME}.inactive.$(date +"%Y%m%dT%H%M%S").xml"
        for disk in $(virsh domblklist "$VM_NAME" --details | grep "file" | grep "disk" | awk '{print $3"="$4}'); do
                disk_name="$(echo "${disk}" | awk -F'=' '{print $1}')"
                src_disk_path="$(echo "${disk}" | awk -F'=' '{print $2}')"
                if [ ! -f "${src_disk_path}" ]; then
                        log "Source disk ${disk_name} not found in ${src_disk_path}" "ERROR"
                        break
                fi
                dst_disk_path="${DST_DIR}/$(basename "${src_disk_path}")"
                log "Found disk ${disk_name} in ${src_disk_path}"

                if [ "${src_disk_path}" == "${dst_disk_path}" ]; then
                        log "Source and destination are identical. Won't do anything" "ERROR"
                        continue
                fi

                if [ "${xml_dumped}" == false ]; then
                        log "Exporting ${VM_NAME} to ${vm_xml}"
                        virsh dumpxml --inactive "${VM_NAME}" > "${vm_xml}"
                        if [ $? != 0 ]; then
                                log "VM $VM_NAME dump failed. Not trying to migrate it" "ERROR"
                                break
                        else
                                xml_dumped=true
                                xml_ok=true
                        fi
                        if [ "${DRY_RUN}" == true ]; then
                            log "Would undefine ${VM_NAME}"
                        else
                            log "Undefining ${VM_NAME}"
                            virsh undefine "${VM_NAME}" --keep-nvram
                            if [ $? != 0 ]; then
                                    log "Undefining $VM_NAME failed" "ERROR"
                                    break
                            fi
                        fi
                fi

                if [ "${VM_IS_OFFLINE}" == true ]; then
                        if [ "${DRY_RUN}" == true ]; then
                            log "Would cold move disk ${disk_name} to \"${dst_disk_path}\""
                        else
                            log "Cold moving disk ${disk_name} to \"${dst_disk_path}\""
                            cp --preserve "${src_disk_path}" "${dst_disk_path}"
                        fi
                else
                        if [ "${DRY_RUN}" == true ]; then
                            log "Would hot move disk ${disk_name} to \"${dst_disk_path}\""
                        else
                            log "Hot moving disk ${disk_name} to \"${dst_disk_path}\""
                            virsh blockcopy "${VM_NAME}" "${disk_name}" --dest="${dst_disk_path}" --wait --pivot --verbose
                        fi
                fi
                if [ $? != 0 ]; then
                        log "Failed to blockcopy $VM_NAME ${disk_name} to to ${dst_disk_path}" "ERROR"
                        disk_pivoted=false
                        break
                else
                        # Check if disk image is not in use anymore
                        lsof "${src_disk_path}" > /dev/null 2>&1
                        if [ $? -eq 0 ]; then
                                if [ "${DRY_RUN}" == true ]; then
                                        log "Disk ${src_disk_path} is in use by $(lsof "${src_disk_path}")"
                                else
                                        log "Disk ${src_disk_path} is still in use by $(lsof "${src_disk_path}")" "ERROR"
                                fi
                        else
                                disk_pivoted=true
                                if [ "${DELETE_SOURCE}" == true ]; then
                                        if [ "${DRY_RUN}" == true ]; then
                                            log "Would delete source disk ${src_disk_path}"
                                        else
                                            log "Deleting source disk ${src_disk_path}"
                                            rm "${src_disk_path}" || log "Cannot delete old disk image" "ERROR"
                                        fi
                                else
                                        old_disk_path="${src_disk_path}.old.$(date +"%Y%m%dT%H%M%S")"
                                        if [ "${DRY_RUN}" == true ]; then
                                            log "Would rename original file to ${old_disk_path}"
                                        else
                                            log "Renaming original file to ${old_disk_path}"
                                            mv "${src_disk_path}" "${old_disk_path}" || log "Cannot rename old disk image" "ERROR"
                                        fi
                                fi
                        fi
                fi
                if [ "${DRY_RUN}" == true ]; then
                    log "Would modify XML disk path in ${vm_xml} from \"${src_disk_path}\" to \"${dst_disk_path}\""
                else
                    log "Modifying disk path from \"${src_disk_path}\" to \"${dst_disk_path}\""
                    sed -i "s#${src_disk_path}#${dst_disk_path}#g" "${vm_xml}"
                    if [ $? != 0 ]; then
                            log "Failed to modify XML file ${vm_xml}" "ERROR"
                            if [ "${disk_pivoted}" == false ]; then
                                    log "Stopping operation since disks did not pivot yet"
                                     break
                            else
                                    log "Continuing operations, but xml file is bad" "ERROR"
                                    xml_ok=false
                            fi
                    fi
                    if ! grep "${dst_disk_path}" "$vm_xml" > /dev/null 2>&1; then
                            log "XML file check did not succeed" "ERROR"
                            xml_ok=false
                    fi
                fi
        done

        if [ "${xml_ok}" == true ]; then
                if [ "${DRY_RUN}" == true ]; then
                        log "Would define VM ${VM_NAME} from ${vm_xml}"
                else
                        log "Redefining VM ${VM_NAME} from ${vm_xml}"
                        virsh define "$vm_xml"
                        if [ $? != 0 ]; then
                               log "Failed to redefine ${VM_NAME}" "ERROR"
                        fi
                fi
        else
                log "XML file is not okay, cannot redefine ${VM_NAME} from ${vm_xml}" "ERROR"
                log "VM ${VM_NAME} is in transient state. Please repair." "ERROR"
        fi
}

# SCRIPT ARGUMENTS
VM_NAME=false
DST_DIR=false
DRY_RUN=false
DELETE_SOURCE=false

function Usage {
        echo "$0"
        echo ""
        echo "$0 --vm=VM_NAME --dest=/path/to/destination_dir [--delete] [--dry]"
        echo ""
        echo "--delete          Delete source file on succesful copy"
        echo "--dry             Don't actually move anything"
        exit 128
}

function GetCommandlineArguments {
        local isFirstArgument=true

        if [ $# -eq 0 ]
        then
                Usage
        fi

        for i in "${@}"; do
                case "$i" in
                        --dry)
                        DRY_RUN=true
                        ;;
                        --delete)
                        DELETE_SOURCE=true
                        ;;
                        --help|-h|--version|-v)
                        Usage
                        ;;
                        --vm=*)
                        VM_NAME="${i##*=}"
                        ;;
                        --dest=*)
                        DST_DIR="${i##*=}"
                        ;;
                        *)
                        if [ $isFirstArgument == false ]; then
                                log "Unknown option '$i'" "CRITICAL"
                                Usage
                        fi
                        ;;
                esac
                isFirstArgument=false
        done
}

GetCommandlineArguments "${@}"




[ "${DRY_RUN}" == true ] && log "Running in DRY mode. Nothing will actually be done" "NOTICE"

if [ "${VM_NAME}" == false ] || [ "${DST_DIR}" == false ]; then
        log "Please run $0 vm_name dest_dir [dry_run] [delete_source]"
        exit 1
fi

DST_DIR="$(realpath "${DST_DIR}")"

[ ! -d "${DST_DIR}" ] && mkdir "${DST_DIR}" && chown qemu:qemu "${DST_DIR}"
if [ ! -w "${DST_DIR}" ]; then
        log "Destination dir ${DST_DIR} is not writable" "ERROR"
        exit 1
fi

if ! virsh list --name --all | grep "^${VM_NAME}$" > /dev/null 2>&1; then
        log "VM ${VM_NAME} not found via virsh list" "ERROR"
        exit 1
fi

VM_IS_OFFLINE=false
if [ "$(virsh domstate "${VM_NAME}")" == "shut off" ]; then
        VM_IS_OFFLINE=true
fi

move_storage "${VM_NAME}" "${DST_DIR}"


log "List of transient domains"
virsh list --transient | grep "${VM_NAME}"
virsh list --transient >> "$LOG_FILE" 2>&1

log "End of line"

if [ "${SCRIPT_GOOD}" == true ]; then
        exit 0
else
        exit 1
fi
