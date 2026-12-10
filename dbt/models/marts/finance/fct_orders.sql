{{
    config(
        materialized = 'incremental',
        incremental_strategy = 'merge',
        unique_key = 'order_id',
        on_schema_change = 'append_new_columns',
        partition_by = {
            'field': 'order_date',
            'data_type': 'date',
            'granularity': 'day'
        },
        cluster_by = ['customer_id', 'order_status'],
        tags = ['finance']
    )
}}

with orders as (
    select
        order_id,
        customer_id,
        order_status,
        order_date,
        order_timestamp
    from {{ ref('stg_orders') }}
    {% if is_incremental() %}
    where order_date >= (
        select date_sub(max(order_date), interval 3 day)
        from {{ this }}
    )
    {% endif %}
),

order_items as (
    select
        oi_src.order_id,
        count(oi_src.order_item_id) as total_items_count,
        sum(oi_src.quantity) as total_units_count,
        sum(oi_src.line_total) as gross_order_amount
    from {{ ref('stg_order_items') }} as oi_src
    {% if is_incremental() %}
    where exists (
        select 1
        from orders as o
        where o.order_id = oi_src.order_id
    )
    {% endif %}
    group by oi_src.order_id
),

payments as (
    select
        p_src.order_id,
        sum(case when p_src.payment_status = 'success' then p_src.payment_amount else 0 end) as total_paid_amount,
        sum(case when p_src.payment_status = 'refunded' then p_src.payment_amount else 0 end) as total_refunded_amount
    from {{ ref('stg_payments') }} as p_src
    {% if is_incremental() %}
    where exists (
        select 1
        from orders as o
        where o.order_id = p_src.order_id
    )
    {% endif %}
    group by p_src.order_id
)

select
    o.order_id,
    o.customer_id,
    o.order_status,
    o.order_date,
    o.order_timestamp,
    cast(coalesce(oi.total_items_count, 0) as int64) as total_items_count,
    cast(coalesce(oi.total_units_count, 0) as int64) as total_units_count,
    cast(coalesce(oi.gross_order_amount, 0) as numeric) as gross_order_amount,
    cast(coalesce(p.total_paid_amount, 0) as numeric) as total_paid_amount,
    cast(coalesce(p.total_refunded_amount, 0) as numeric) as total_refunded_amount,
    cast(
        case
            when o.order_status in ('completed', 'shipped')
                then coalesce(oi.gross_order_amount, 0) - coalesce(p.total_refunded_amount, 0)
            else 0
        end
        as numeric
    ) as net_order_revenue,
    cast(coalesce(p.total_paid_amount, 0) > 0 as bool) as is_paid
from orders as o
left join order_items as oi on o.order_id = oi.order_id
left join payments as p on o.order_id = p.order_id
